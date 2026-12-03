        # SCRIPT RUN AS ADMIN
        If (!([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]"Administrator"))
        {Start-Process PowerShell.exe -ArgumentList ("-NoProfile -ExecutionPolicy Bypass -File `"{0}`"" -f $PSCommandPath) -Verb RunAs
        Exit}
        $Host.UI.RawUI.WindowTitle = $myInvocation.MyCommand.Definition + " (Administrator)"
        $Host.UI.RawUI.BackgroundColor = "Black"
        $Host.PrivateData.ProgressBackgroundColor = "Black"
        $Host.PrivateData.ProgressForegroundColor = "White"
        Clear-Host

# paths
$TaskName    = "Stretched Resolution"
$Dir         = "$env:ProgramData\StretchedResolution"
$ConfigFile  = "$Dir\config.json"
$CsFile      = "$Dir\display.cs"
$WatcherFile = "$Dir\watcher.ps1"
$LaunchFile  = "$Dir\launch.ps1"
$ToggleFile  = "$Dir\toggle.ps1"

# display + nvapi helpers (also used by the watcher)
$DisplayCs = @'
using System;
using System.Runtime.InteropServices;

public static class Disp
{
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct DEVMODE
    {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmDeviceName;
        public short dmSpecVersion;
        public short dmDriverVersion;
        public short dmSize;
        public short dmDriverExtra;
        public int dmFields;
        public int dmPositionX;
        public int dmPositionY;
        public int dmDisplayOrientation;
        public int dmDisplayFixedOutput;
        public short dmColor;
        public short dmDuplex;
        public short dmYResolution;
        public short dmTTOption;
        public short dmCollate;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmFormName;
        public short dmLogPixels;
        public int dmBitsPerPel;
        public int dmPelsWidth;
        public int dmPelsHeight;
        public int dmDisplayFlags;
        public int dmDisplayFrequency;
        public int dmICMMethod;
        public int dmICMIntent;
        public int dmMediaType;
        public int dmDitherType;
        public int dmReserved1;
        public int dmReserved2;
        public int dmPanningWidth;
        public int dmPanningHeight;
    }

    const int DM_PELSWIDTH = 0x80000;
    const int DM_PELSHEIGHT = 0x100000;
    const int DM_DISPLAYFREQUENCY = 0x400000;
    const int CDS_UPDATEREGISTRY = 0x1;
    const int CDS_TEST = 0x2;

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern bool EnumDisplaySettingsW(string deviceName, int modeNum, ref DEVMODE devMode);

    // EDS_RAWMODE also returns modes Windows hides because it thinks the monitor cannot show them
    // (happens with custom resolutions, especially with the monitor disabled in Device Manager)
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern bool EnumDisplaySettingsExW(string deviceName, int modeNum, ref DEVMODE devMode, int flags);
    const int EDS_RAWMODE = 0x2;

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern int ChangeDisplaySettingsExW(string deviceName, ref DEVMODE devMode, IntPtr hwnd, int flags, IntPtr lParam);

    [DllImport("user32.dll", CharSet = CharSet.Unicode, EntryPoint = "ChangeDisplaySettingsExW")]
    static extern int ChangeDisplaySettingsExReset(string deviceName, IntPtr devMode, IntPtr hwnd, int flags, IntPtr lParam);

    static DEVMODE NewMode()
    {
        DEVMODE dm = new DEVMODE();
        dm.dmSize = (short)Marshal.SizeOf(typeof(DEVMODE));
        return dm;
    }

    // mode: -1 current, -2 registry (saved desktop resolution)
    public static int[] Get(int mode)
    {
        DEVMODE dm = NewMode();
        if (!EnumDisplaySettingsW(null, mode, ref dm)) return null;
        return new int[] { dm.dmPelsWidth, dm.dmPelsHeight, dm.dmDisplayFrequency };
    }

    // largest resolution the primary display lists, at its highest refresh rate
    public static int[] Largest()
    {
        DEVMODE dm = NewMode();
        int w = 0, h = 0, hz = 0;
        long area = 0;
        for (int i = 0; EnumDisplaySettingsW(null, i, ref dm); i++)
        {
            long a = (long)dm.dmPelsWidth * dm.dmPelsHeight;
            if (a > area || (a == area && dm.dmDisplayFrequency > hz))
            {
                area = a; w = dm.dmPelsWidth; h = dm.dmPelsHeight; hz = dm.dmDisplayFrequency;
            }
        }
        return new int[] { w, h, hz };
    }

    // refresh rate of the w x h mode closest to hz (143.99 Hz custom modes show up as 143),
    // ties go to the higher one, 0 if Windows does not list w x h at all
    public static int BestHz(int w, int h, int hz)
    {
        return BestHz(w, h, hz, false);
    }

    public static int BestHz(int w, int h, int hz, bool raw)
    {
        DEVMODE dm = NewMode();
        int best = 0;
        for (int i = 0; EnumDisplaySettingsExW(null, i, ref dm, raw ? EDS_RAWMODE : 0); i++)
        {
            if (dm.dmPelsWidth != w || dm.dmPelsHeight != h) continue;
            int f = dm.dmDisplayFrequency;
            if (hz <= 0)
            {
                if (f > best) best = f;
                continue;
            }
            int d = Math.Abs(f - hz);
            int bd = Math.Abs(best - hz);
            if (best == 0 || d < bd || (d == bd && f > best)) best = f;
        }
        return best;
    }

    public static string ListModes(bool raw)
    {
        DEVMODE dm = NewMode();
        System.Collections.Generic.List<string> seen = new System.Collections.Generic.List<string>();
        for (int i = 0; EnumDisplaySettingsExW(null, i, ref dm, raw ? EDS_RAWMODE : 0); i++)
        {
            string s = dm.dmPelsWidth + "x" + dm.dmPelsHeight + "@" + dm.dmDisplayFrequency;
            if (!seen.Contains(s)) seen.Add(s);
        }
        return string.Join(", ", seen.ToArray());
    }

    delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll")]
    static extern bool EnumWindows(EnumWindowsProc callback, IntPtr lParam);

    [DllImport("user32.dll")]
    static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);

    [DllImport("user32.dll")]
    static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll")]
    static extern IntPtr GetWindow(IntPtr hWnd, uint cmd);

    // true if one of the processes has a visible top-level window (minimized counts, alt-tab keeps it)
    public static bool HasWindow(int[] pids)
    {
        bool found = false;
        EnumWindows(delegate(IntPtr hWnd, IntPtr lParam)
        {
            uint pid;
            GetWindowThreadProcessId(hWnd, out pid);
            for (int i = 0; i < pids.Length; i++)
            {
                if ((uint)pids[i] == pid && IsWindowVisible(hWnd) && GetWindow(hWnd, 4) == IntPtr.Zero)
                {
                    found = true;
                    return false;
                }
            }
            return true;
        }, IntPtr.Zero);
        return found;
    }

    public static bool HasMode(int w, int h, int hz)
    {
        DEVMODE dm = NewMode();
        for (int i = 0; EnumDisplaySettingsW(null, i, ref dm); i++)
        {
            if (dm.dmPelsWidth == w && dm.dmPelsHeight == h && (hz <= 0 || dm.dmDisplayFrequency == hz)) return true;
        }
        return false;
    }

    // persist = false: dynamic change only, a reboot or Reset() returns to the saved resolution
    public static int Set(int w, int h, int hz, bool persist)
    {
        DEVMODE dm = NewMode();
        if (!EnumDisplaySettingsW(null, -1, ref dm)) return -100;
        dm.dmPelsWidth = w;
        dm.dmPelsHeight = h;
        dm.dmFields = DM_PELSWIDTH | DM_PELSHEIGHT;
        if (hz > 0)
        {
            dm.dmDisplayFrequency = hz;
            dm.dmFields |= DM_DISPLAYFREQUENCY;
        }
        int r = ChangeDisplaySettingsExW(null, ref dm, IntPtr.Zero, CDS_TEST, IntPtr.Zero);
        if (r != 0) return r;
        return ChangeDisplaySettingsExW(null, ref dm, IntPtr.Zero, persist ? CDS_UPDATEREGISTRY : 0, IntPtr.Zero);
    }

    // back to the saved desktop resolution
    public static int Reset()
    {
        return ChangeDisplaySettingsExReset(null, IntPtr.Zero, IntPtr.Zero, 0, IntPtr.Zero);
    }
}

// nvapi custom resolution
// layouts checked against NVIDIA/nvapi nvapi.h (pack 8):
// NV_TIMING_INPUT 32 bytes, NV_TIMING 96 bytes, NV_CUSTOM_DISPLAY 144 bytes (timing at offset 44)
public static class Nv
{
    [DllImport("nvapi64.dll", EntryPoint = "nvapi_QueryInterface", CallingConvention = CallingConvention.Cdecl)]
    static extern IntPtr QueryInterface(uint id);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int DInit();
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int DPrimary(out uint displayId);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int DTiming(uint displayId, IntPtr input, IntPtr timing);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int DEnum(uint displayId, uint index, IntPtr cust);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int DTry(uint[] ids, uint count, IntPtr cust);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int DSave(uint[] ids, uint count, uint outputOnly, uint monitorOnly);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int DRevert(uint[] ids, uint count);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int DDelete(uint[] ids, uint count, IntPtr cust);

    const uint ID_INIT    = 0x0150E828;
    const uint ID_PRIMARY = 0x1E9D8A31;
    const uint ID_TIMING  = 0x175167E9;
    const uint ID_ENUM    = 0xA2072D59;
    const uint ID_TRY     = 0x1F7DB630;
    const uint ID_SAVE    = 0x49882876;
    const uint ID_REVERT  = 0xCBBD40F0;
    const uint ID_DELETE  = 0x552E5B9B;

    const int INPUT_SIZE = 32;
    const int TIMING_SIZE = 96;
    const int CUSTOM_SIZE = 144;
    const int T = 44; // NV_TIMING offset inside NV_CUSTOM_DISPLAY
    const int INPUT_VER = INPUT_SIZE | (1 << 16);
    const int CUSTOM_VER = CUSTOM_SIZE | (1 << 16);

    static Delegate Fn(uint id, Type type)
    {
        IntPtr p = QueryInterface(id);
        if (p == IntPtr.Zero) throw new Exception("NVAPI function 0x" + id.ToString("X8") + " is not available in this driver");
        return Marshal.GetDelegateForFunctionPointer(p, type);
    }

    static IntPtr Alloc(int size)
    {
        IntPtr p = Marshal.AllocHGlobal(size);
        for (int i = 0; i < size; i++) Marshal.WriteByte(p, i, 0);
        return p;
    }

    static void WriteFloat(IntPtr p, int offset, float v)
    {
        Marshal.WriteInt32(p, offset, BitConverter.ToInt32(BitConverter.GetBytes(v), 0));
    }

    static int U16(IntPtr p, int offset)
    {
        return Marshal.ReadInt16(p, offset) & 0xFFFF;
    }

    public static void Free(IntPtr p)
    {
        if (p != IntPtr.Zero) Marshal.FreeHGlobal(p);
    }

    public static int Init()
    {
        return ((DInit)Fn(ID_INIT, typeof(DInit)))();
    }

    public static uint PrimaryDisplay()
    {
        uint id;
        int s = ((DPrimary)Fn(ID_PRIMARY, typeof(DPrimary)))(out id);
        if (s != 0) throw new Exception("NvAPI_DISP_GetGDIPrimaryDisplayId failed (" + s + ")");
        return id;
    }

    // returns a filled NV_CUSTOM_DISPLAY for a saved custom resolution that matches, or IntPtr.Zero
    public static IntPtr FindCustom(uint displayId, int w, int h, int hz)
    {
        DEnum en = (DEnum)Fn(ID_ENUM, typeof(DEnum));
        for (uint i = 0; i < 64; i++)
        {
            IntPtr buf = Alloc(CUSTOM_SIZE);
            Marshal.WriteInt32(buf, 0, CUSTOM_VER);
            if (en(displayId, i, buf) != 0)
            {
                Free(buf);
                break;
            }
            int cw = Marshal.ReadInt32(buf, 4);
            int ch = Marshal.ReadInt32(buf, 8);
            int rr = U16(buf, T + 36);
            int rrx1k = (int)Math.Round(Marshal.ReadInt32(buf, T + 40) / 1000.0);
            if (cw == w && ch == h && (hz <= 0 || Math.Abs(rr - hz) <= 1 || Math.Abs(rrx1k - hz) <= 1)) return buf;
            Free(buf);
        }
        return IntPtr.Zero;
    }

    // timingType: 6 CVT reduced blanking, 1 auto, 5 CVT
    public static IntPtr Build(uint displayId, int w, int h, int hz, int timingType, out int status)
    {
        IntPtr input = Alloc(INPUT_SIZE);
        IntPtr timing = Alloc(TIMING_SIZE);
        try
        {
            Marshal.WriteInt32(input, 0, INPUT_VER);
            Marshal.WriteInt32(input, 4, w);
            Marshal.WriteInt32(input, 8, h);
            WriteFloat(input, 12, (float)hz);
            Marshal.WriteInt32(input, 28, timingType);
            status = ((DTiming)Fn(ID_TIMING, typeof(DTiming)))(displayId, input, timing);
            if (status != 0) return IntPtr.Zero;

            IntPtr cust = Alloc(CUSTOM_SIZE);
            Marshal.WriteInt32(cust, 0, CUSTOM_VER);
            Marshal.WriteInt32(cust, 4, w);
            Marshal.WriteInt32(cust, 8, h);
            Marshal.WriteInt32(cust, 12, 32);
            Marshal.WriteInt32(cust, 16, 0);
            WriteFloat(cust, 20, 0f);
            WriteFloat(cust, 24, 0f);
            WriteFloat(cust, 28, 1f);
            WriteFloat(cust, 32, 1f);
            WriteFloat(cust, 36, 1f);
            WriteFloat(cust, 40, 1f);
            byte[] t = new byte[TIMING_SIZE];
            Marshal.Copy(timing, t, 0, TIMING_SIZE);
            Marshal.Copy(t, 0, IntPtr.Add(cust, T), TIMING_SIZE);
            return cust;
        }
        finally
        {
            Free(input);
            Free(timing);
        }
    }

    // sanity check before the timing is sent to the monitor
    public static bool Valid(IntPtr cust, int w, int h, int hz)
    {
        int hv = U16(cust, T + 0);
        int ht = U16(cust, T + 8);
        int vv = U16(cust, T + 12);
        int vt = U16(cust, T + 20);
        long pclk = (uint)Marshal.ReadInt32(cust, T + 28);
        if (hv != w || vv != h || ht <= hv || vt <= vv || pclk <= 0) return false;
        double rr = pclk * 10000.0 / ((double)ht * vt);
        return Math.Abs(rr - hz) <= 2.0;
    }

    public static string Describe(IntPtr cust)
    {
        long pclk = (uint)Marshal.ReadInt32(cust, T + 28);
        int ht = U16(cust, T + 8);
        int vt = U16(cust, T + 20);
        double rr = pclk * 10000.0 / ((double)ht * vt);
        return string.Format("{0}x{1}  total {2}x{3}  pixel clock {4:0.00} MHz  {5:0.000} Hz",
            Marshal.ReadInt32(cust, 4), Marshal.ReadInt32(cust, 8), ht, vt, pclk / 100.0, rr);
    }

    public static int Try(uint displayId, IntPtr cust)
    {
        return ((DTry)Fn(ID_TRY, typeof(DTry)))(new uint[] { displayId }, 1, cust);
    }

    public static int Save(uint displayId)
    {
        return ((DSave)Fn(ID_SAVE, typeof(DSave)))(new uint[] { displayId }, 1, 0, 1);
    }

    public static int Revert(uint displayId)
    {
        return ((DRevert)Fn(ID_REVERT, typeof(DRevert)))(new uint[] { displayId }, 1);
    }

    public static int Delete(uint displayId, IntPtr cust)
    {
        return ((DDelete)Fn(ID_DELETE, typeof(DDelete)))(new uint[] { displayId }, 1, cust);
    }

    // deletes every saved custom resolution on the display, returns how many, or -1 if a delete failed
    public static int DeleteAll(uint displayId)
    {
        DEnum en = (DEnum)Fn(ID_ENUM, typeof(DEnum));
        DDelete del = (DDelete)Fn(ID_DELETE, typeof(DDelete));
        int n = 0;
        for (int guard = 0; guard < 64; guard++)
        {
            IntPtr buf = Alloc(CUSTOM_SIZE);
            Marshal.WriteInt32(buf, 0, CUSTOM_VER);
            if (en(displayId, 0, buf) != 0)
            {
                Free(buf);
                break;
            }
            int s = del(new uint[] { displayId }, 1, buf);
            Free(buf);
            if (s != 0) return -1;
            n++;
        }
        return n;
    }
}
'@

# background watcher: switches resolution when a game starts, restores it when the game closes/IT WILL GO ABCK TO NORMAL IF GAME DIDNT LUNCH FOR LONG
$WatcherPs = @'
$Dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$Log = Join-Path $Dir "watcher.log"
function Write-Log([string]$m) { try { Add-Content -Path $Log -Value ("{0}  {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $m) } catch {} }
Set-Content -Path $Log -Value "" -ErrorAction SilentlyContinue

# stay out of the way of the game
try { (Get-Process -Id $PID).PriorityClass = "BelowNormal" } catch {}

Write-Log "starting"
try {
$cfg = Get-Content (Join-Path $Dir "config.json") -Raw | ConvertFrom-Json
Add-Type -Path (Join-Path $Dir "display.cs")
} catch {
Write-Log ("startup failed: " + $_.Exception.Message)
exit
}
Write-Log ("config: {0}x{1} @ {2}Hz, native {3}x{4}" -f $cfg.Width, $cfg.Height, $cfg.Hz, $cfg.NativeWidth, $cfg.NativeHeight)

$games = @($cfg.Games | Where-Object { $_ })
$names = @($games | ForEach-Object { [IO.Path]::GetFileNameWithoutExtension($_) })

function Test-GameRunning {
foreach ($n in $names) { if (Get-Process -Name $n -ErrorAction SilentlyContinue) { return $true } }
return $false
}

# saved as the desktop resolution (not a temporary change), so alt-tab out of
# fullscreen keeps the stretched resolution instead of dropping back to native
# always the exact w x h; refresh rate tried in this order:
# closest in the normal mode list, closest in the raw mode list, the configured Hz, then any Hz.
# stops at the first attempt that leaves the screen on w x h, and logs every attempt
function Set-Mode([int]$w, [int]$h, [int]$hz) {
$listed = [Disp]::BestHz($w, $h, $hz, $false)
$raw = [Disp]::BestHz($w, $h, $hz, $true)
if ($listed -eq 0) {
Write-Log ("{0}x{1} not in the normal mode list: {2}" -f $w, $h, [Disp]::ListModes($false))
if ($raw -eq 0) { Write-Log ("{0}x{1} not in the raw mode list either: {2}" -f $w, $h, [Disp]::ListModes($true)) }
}
$tries = @()
foreach ($f in @($listed, $raw, $hz)) { if ($f -gt 0 -and $tries -notcontains $f) { $tries += $f } }
$tries += 0
$r = -1
foreach ($f in $tries) {
$r = [Disp]::Set($w, $h, $f, $true)
$now = [Disp]::Get(-1)
if ($now) { Write-Log ("set {0}x{1}@{2} -> result {3}, screen now {4}x{5}@{6}" -f $w, $h, $f, $r, $now[0], $now[1], $now[2]) }
if ($r -eq 0 -and $now -and $now[0] -eq $w -and $now[1] -eq $h) { break }
}
return $r
}

function Enter-Game {
Write-Log "game started"
Set-Mode ([int]$cfg.Width) ([int]$cfg.Height) ([int]$cfg.Hz) | Out-Null
}

function Restore-Native {
return (Set-Mode ([int]$cfg.NativeWidth) ([int]$cfg.NativeHeight) ([int]$cfg.Hz))
}

function Get-GamePids {
return @(foreach ($n in $names) { Get-Process -Name $n -ErrorAction SilentlyContinue | ForEach-Object { $_.Id } })
}

function Test-GameWindow($ids) {
if (@($ids).Count -eq 0) { return $false }
return [Disp]::HasWindow([int[]]@($ids))
}

# native comes back as soon as the game window is gone: games keep their process alive for a few
# seconds after the window closes (anti-cheat, saving), waiting for the process made the switch late.
# the window has to be missing for ~1 second, so a game re-creating its window does not trigger it,
# and if the window comes back the stretched resolution is set again
function Wait-GameExit {
$seen = $false
$missing = 0
$restored = $false
$ids = @(Get-GamePids)
$scan = Get-Date
while ($true) {
if (((Get-Date) - $scan).TotalSeconds -ge 2) {
$ids = @(Get-GamePids)
$scan = Get-Date
if ($ids.Count -eq 0) { break }
}
if (Test-GameWindow $ids) {
$seen = $true
$missing = 0
if ($restored) {
Write-Log "game window back"
Enter-Game
$restored = $false
}
} elseif ($seen -and -not $restored) {
$missing++
if ($missing -ge 3) {
Write-Log "game window closed"
Restore-Native | Out-Null
$restored = $true
}
}
Start-Sleep -Milliseconds 300
}
if (-not $restored) {
Write-Log "game closed"
Restore-Native | Out-Null
}
}

# process names in this trace can be cut at 15 characters, so match a prefix and verify the full name after
$conditions = foreach ($g in $games) {
$prefix = $g
if ($prefix.Length -gt 14) { $prefix = $prefix.Substring(0, 14) }
"ProcessName LIKE '" + (($prefix -replace "'", "''") -replace '\[', '[[]') + "%'"
}
$query = "SELECT ProcessID, ProcessName FROM Win32_ProcessStartTrace WHERE " + ($conditions -join " OR ")

$poll = $false
try {
Register-CimIndicationEvent -Query $query -SourceIdentifier "GameStart" -ErrorAction Stop
} catch {
Write-Log ("event subscription failed, polling instead: " + $_.Exception.Message)
$poll = $true
}

Write-Log ("watching: " + ($games -join ", "))

# if the pc crashed or was restarted mid-game, the stretched resolution is still saved, put native back
if (Test-GameRunning) { Enter-Game; Wait-GameExit } else { Restore-Native | Out-Null }

while ($true) {
try {
if ($poll) {
while (-not (Test-GameRunning)) { Start-Sleep -Seconds 2 }
} else {
$e = Wait-Event -SourceIdentifier "GameStart"
$procId = $e.SourceEventArgs.NewEvent.ProcessID
Remove-Event -EventIdentifier $e.EventIdentifier
$match = $false
try {
$p = Get-Process -Id $procId -ErrorAction Stop
if ($names -contains $p.ProcessName) { $match = $true }
} catch {}
if (-not $match) { continue }
}
Enter-Game
Wait-GameExit
Get-Event -SourceIdentifier "GameStart" -ErrorAction SilentlyContinue | Remove-Event
} catch {
Write-Log ("error: " + $_.Exception.Message)
if (-not (Test-GameRunning)) { Restore-Native | Out-Null }
Start-Sleep -Seconds 5
}
}
'@

# desktop shortcut target:  switch first and then start the game,TO AVOID GAME DETECTED RES 
# so the game already sees the stretched resolution when it starts. the watcher restores native on exit
$LaunchPs = @'
param([int]$Index = 0)
$Dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$cfg = Get-Content (Join-Path $Dir "config.json") -Raw | ConvertFrom-Json
Add-Type -Path (Join-Path $Dir "display.cs")

function Set-Best([int]$w, [int]$h, [int]$hz) {
$f = [Disp]::BestHz($w, $h, $hz, $false)
if ($f -le 0) { $f = [Disp]::BestHz($w, $h, $hz, $true) }
if ($f -le 0) { $f = $hz }
$r = [Disp]::Set($w, $h, $f, $true)
if ($r -ne 0) { $r = [Disp]::Set($w, $h, 0, $true) }
return $r
}

Set-Best ([int]$cfg.Width) ([int]$cfg.Height) ([int]$cfg.Hz) | Out-Null
Start-Sleep -Milliseconds 500

$launch = @($cfg.Launch)[$Index]
if ($launch -and $launch.Command) {
if ($launch.Arguments) {
if ($launch.WorkingDir -and (Test-Path -LiteralPath $launch.WorkingDir)) { Start-Process -FilePath $launch.Command -ArgumentList $launch.Arguments -WorkingDirectory $launch.WorkingDir }
else { Start-Process -FilePath $launch.Command -ArgumentList $launch.Arguments }
} else {
if ($launch.WorkingDir -and (Test-Path -LiteralPath $launch.WorkingDir)) { Start-Process -FilePath $launch.Command -WorkingDirectory $launch.WorkingDir }
else { Start-Process -FilePath $launch.Command }
}
}

# if no watched game shows up within 5 minutes (closed the client, login, update), go back to native
$names = @($cfg.Games | Where-Object { $_ } | ForEach-Object { [IO.Path]::GetFileNameWithoutExtension($_) })
$deadline = (Get-Date).AddMinutes(5)
while ((Get-Date) -lt $deadline) {
foreach ($n in $names) { if (Get-Process -Name $n -ErrorAction SilentlyContinue) { exit } }
Start-Sleep -Seconds 2
}
Set-Best ([int]$cfg.NativeWidth) ([int]$cfg.NativeHeight) ([int]$cfg.Hz) | Out-Null
'@

# desktop shortcuts ON / OFF: ON applies the stretched resolution, OFF returns to native.
# no game watcher involved, the user decides when to switch
$TogglePs = @'
param([ValidateSet('On','Off')][string]$Action = 'On')
$Dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$cfg = Get-Content (Join-Path $Dir "config.json") -Raw | ConvertFrom-Json
Add-Type -Path (Join-Path $Dir "display.cs")

if ($Action -eq 'On') {
$w = [int]$cfg.Width
$h = [int]$cfg.Height
$hz = [int]$cfg.Hz
$f = [Disp]::BestHz($w, $h, $hz, $false)
if ($f -le 0) { $f = [Disp]::BestHz($w, $h, $hz, $true) }
if ($f -le 0) { $f = $hz }
$r = [Disp]::Set($w, $h, $f, $true)
if ($r -ne 0) { [Disp]::Set($w, $h, 0, $true) | Out-Null }
} else {
[Disp]::Set([int]$cfg.NativeWidth, [int]$cfg.NativeHeight, [int]$cfg.Hz, $true) | Out-Null
}
'@

Add-Type -TypeDefinition $DisplayCs

function Read-Number([string]$label, [int]$default) {
while ($true) {
$v = Read-Host "$label [$default]"
if ([string]::IsNullOrWhiteSpace($v)) { return $default }
if ($v.Trim() -match '^\d+$') { return [int]$v.Trim() }
Write-Host "Numbers only" -ForegroundColor Red
}
}

function Stop-Watcher {
Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
Where-Object { $_.CommandLine -like "*StretchedResolution\watcher.ps1*" } |
ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
}

# deletes every saved NVIDIA custom resolution matching w x h (the one an older version made)
function Remove-CustomResolution([int]$w, [int]$h, [int]$hz) {
try {
if ([Nv]::Init() -ne 0) { return $false }
$displayId = [Nv]::PrimaryDisplay()
for ($i = 0; $i -lt 8; $i++) {
$cust = [Nv]::FindCustom($displayId, $w, $h, $hz)
if ($cust -eq [IntPtr]::Zero) { return $true }
$st = [Nv]::Delete($displayId, $cust)
[Nv]::Free($cust)
if ($st -ne 0) { return $false }
}
return $true
} catch {
return $false
}
}

#                EDID override (same idea as CRU) 
# the monitor reports only native + the stretched resolution, so Windows and games list the stretched one
# as a normal monitor resolution instead of an NVIDIA custom one

function Get-Bytes([byte[]]$b, [int]$o, [int]$n) {
$r = New-Object byte[] $n
[Array]::Copy($b, $o, $r, 0, $n)
return ,$r
}

# 18-byte detailed timing descriptor -> timing object (null for descriptors, interlaced or broken ones)
function Read-Dtd([byte[]]$b, [int]$o) {
$pclk = [int]$b[$o] + 256 * [int]$b[$o + 1]
if ($pclk -eq 0) { return $null }
if (([int]$b[$o + 17] -band 0x80) -ne 0) { return $null }
$t = [pscustomobject]@{
Pclk = $pclk
HA = [int]$b[$o + 2] + (([int]$b[$o + 4] -band 0xF0) -shl 4)
HB = [int]$b[$o + 3] + (([int]$b[$o + 4] -band 0x0F) -shl 8)
VA = [int]$b[$o + 5] + (([int]$b[$o + 7] -band 0xF0) -shl 4)
VB = [int]$b[$o + 6] + (([int]$b[$o + 7] -band 0x0F) -shl 8)
HFP = [int]$b[$o + 8] + ((([int]$b[$o + 11] -shr 6) -band 3) -shl 8)
HSW = [int]$b[$o + 9] + ((([int]$b[$o + 11] -shr 4) -band 3) -shl 8)
VFP = ([int]$b[$o + 10] -shr 4) + ((([int]$b[$o + 11] -shr 2) -band 3) -shl 4)
VSW = ([int]$b[$o + 10] -band 0x0F) + (([int]$b[$o + 11] -band 3) -shl 4)
HSize = [int]$b[$o + 12] + (([int]$b[$o + 14] -band 0xF0) -shl 4)
VSize = [int]$b[$o + 13] + (([int]$b[$o + 14] -band 0x0F) -shl 8)
Flags = [int]$b[$o + 17] -band 0x1E
Rate = 0.0
}
if ($t.HA -le 0 -or $t.VA -le 0 -or $t.HB -le 0 -or $t.VB -le 0) { return $null }
$t.Rate = $t.Pclk * 10000.0 / (($t.HA + $t.HB) * ($t.VA + $t.VB))
return $t
}

# 20-byte DisplayID detailed timing (type I: 10 kHz units, type VII: 1 kHz units), values stored minus 1
function Read-DisplayIdTiming([byte[]]$b, [int]$o, [bool]$type7) {
$pc = ([int]$b[$o] -bor ([int]$b[$o + 1] -shl 8) -bor ([int]$b[$o + 2] -shl 16)) + 1
if ($type7) { $pclk = [int][math]::Round($pc / 10.0) } else { $pclk = $pc }
if (([int]$b[$o + 3] -band 0x10) -ne 0) { return $null }
$hpos = ([int]$b[$o + 9] -band 0x80) -ne 0
$vpos = ([int]$b[$o + 17] -band 0x80) -ne 0
$flags = 0x18
if ($vpos) { $flags = $flags -bor 0x04 }
if ($hpos) { $flags = $flags -bor 0x02 }
$t = [pscustomobject]@{
Pclk = $pclk
HA = ([int]$b[$o + 4] -bor ([int]$b[$o + 5] -shl 8)) + 1
HB = ([int]$b[$o + 6] -bor ([int]$b[$o + 7] -shl 8)) + 1
HFP = ([int]$b[$o + 8] -bor (([int]$b[$o + 9] -band 0x7F) -shl 8)) + 1
HSW = ([int]$b[$o + 10] -bor ([int]$b[$o + 11] -shl 8)) + 1
VA = ([int]$b[$o + 12] -bor ([int]$b[$o + 13] -shl 8)) + 1
VB = ([int]$b[$o + 14] -bor ([int]$b[$o + 15] -shl 8)) + 1
VFP = ([int]$b[$o + 16] -bor (([int]$b[$o + 17] -band 0x7F) -shl 8)) + 1
VSW = ([int]$b[$o + 18] -bor ([int]$b[$o + 19] -shl 8)) + 1
HSize = 0
VSize = 0
Flags = $flags
Rate = 0.0
}
$t.Rate = $t.Pclk * 10000.0 / (($t.HA + $t.HB) * ($t.VA + $t.VB))
return $t
}

# every timing the EDID describes in detail: base block, CEA extension, DisplayID extension
function Get-EdidTimings([byte[]]$e) {
$list = @()
foreach ($o in 54, 72, 90, 108) { $t = Read-Dtd $e $o; if ($t) { $list += $t } }
$blocks = [math]::Floor($e.Length / 128)
for ($n = 1; $n -lt $blocks; $n++) {
$s = $n * 128
if ($e[$s] -eq 0x02) {
$d = [int]$e[$s + 2]
if ($d -ge 4) {
for ($o = $s + $d; $o + 18 -le $s + 127; $o += 18) {
if ([int]$e[$o] -eq 0 -and [int]$e[$o + 1] -eq 0) { break }
$t = Read-Dtd $e $o
if ($t) { $list += $t }
}
}
} elseif ($e[$s] -eq 0x70) {
$end = $s + 5 + [int]$e[$s + 2]
if ($end -gt $s + 127) { $end = $s + 127 }
$i = $s + 5
while ($i + 3 -le $end) {
$tag = [int]$e[$i]
$len = [int]$e[$i + 2]
if ($tag -eq 0 -and $len -eq 0) { break }
if ($tag -eq 0x03 -or $tag -eq 0x22) {
for ($k = 0; $k + 20 -le $len; $k += 20) {
$t = Read-DisplayIdTiming $e ($i + 3 + $k) ($tag -eq 0x22)
if ($t) { $list += $t }
}
}
$i += 3 + $len
}
}
}
return $list
}

# native w x h timing closest to hz (ties go to the higher rate)
function Select-NativeTiming($timings, [int]$w, [int]$h, [int]$hz) {
$best = $null
foreach ($t in @($timings)) {
if ($t.HA -ne $w -or $t.VA -ne $h) { continue }
if (-not $best) { $best = $t; continue }
$d = [math]::Abs($t.Rate - $hz)
$bd = [math]::Abs($best.Rate - $hz)
if ($d -lt $bd -or ($d -eq $bd -and $t.Rate -gt $best.Rate)) { $best = $t }
}
return $best
}

# CVT reduced blanking timing from the NVIDIA driver, used when the EDID has no native timing at hz
function Get-CvtTiming([int]$w, [int]$h, [int]$hz) {
try {
if ([Nv]::Init() -ne 0) { return $null }
$st = 0
$buf = [Nv]::Build([Nv]::PrimaryDisplay(), $w, $h, $hz, 6, [ref]$st)
if ($buf -eq [IntPtr]::Zero) { return $null }
$M = [System.Runtime.InteropServices.Marshal]
$T = 44
$ha = $M::ReadInt16($buf, $T + 0) -band 0xFFFF
$htot = $M::ReadInt16($buf, $T + 8) -band 0xFFFF
$va = $M::ReadInt16($buf, $T + 12) -band 0xFFFF
$vtot = $M::ReadInt16($buf, $T + 20) -band 0xFFFF
$flags = 0x18
if ($M::ReadByte($buf, $T + 22) -eq 0) { $flags = $flags -bor 0x04 }
if ($M::ReadByte($buf, $T + 10) -eq 0) { $flags = $flags -bor 0x02 }
$t = [pscustomobject]@{
Pclk = $M::ReadInt32($buf, $T + 28)
HA = $ha
HB = $htot - $ha
HFP = $M::ReadInt16($buf, $T + 4) -band 0xFFFF
HSW = $M::ReadInt16($buf, $T + 6) -band 0xFFFF
VA = $va
VB = $vtot - $va
VFP = $M::ReadInt16($buf, $T + 16) -band 0xFFFF
VSW = $M::ReadInt16($buf, $T + 18) -band 0xFFFF
HSize = 0
VSize = 0
Flags = $flags
Rate = 0.0
}
[Nv]::Free($buf)
if ($t.HA -ne $w -or $t.VA -ne $h -or $t.HB -le 0 -or $t.VB -le 0) { return $null }
$t.Rate = $t.Pclk * 10000.0 / (($t.HA + $t.HB) * ($t.VA + $t.VB))
return $t
} catch {
return $null
}
}

# stretched timing built from the native one: same blanking, same vertical total and line rate,
# only fewer active pixels, so the monitor sees the same frequencies as native
function New-StretchTiming($native, [int]$w, [int]$h) {
$t = $native.PSObject.Copy()
$t.HA = $w
$t.VA = $h
$t.Pclk = [int][math]::Ceiling(($w + $native.HB) * ($h + $native.VB) * $native.Rate / 10000.0)
$t.Rate = $t.Pclk * 10000.0 / (($t.HA + $t.HB) * ($t.VA + $t.VB))
return $t
}

# timing object -> 18-byte detailed timing descriptor (null if it does not fit the format)
function New-DtdBytes($t) {
if ($t.Pclk -lt 1 -or $t.Pclk -gt 65535 -or $t.HA -gt 4095 -or $t.HB -gt 4095 -or $t.VA -gt 4095 -or $t.VB -gt 4095) { return $null }
if ($t.HFP -gt 1023 -or $t.HSW -gt 1023 -or $t.VFP -gt 63 -or $t.VSW -gt 63) { return $null }
$hs = [math]::Min([int]$t.HSize, 4095)
$vs = [math]::Min([int]$t.VSize, 4095)
$d = New-Object byte[] 18
$d[0] = $t.Pclk -band 0xFF
$d[1] = ($t.Pclk -shr 8) -band 0xFF
$d[2] = $t.HA -band 0xFF
$d[3] = $t.HB -band 0xFF
$d[4] = ((($t.HA -shr 8) -band 0x0F) -shl 4) -bor (($t.HB -shr 8) -band 0x0F)
$d[5] = $t.VA -band 0xFF
$d[6] = $t.VB -band 0xFF
$d[7] = ((($t.VA -shr 8) -band 0x0F) -shl 4) -bor (($t.VB -shr 8) -band 0x0F)
$d[8] = $t.HFP -band 0xFF
$d[9] = $t.HSW -band 0xFF
$d[10] = (($t.VFP -band 0x0F) -shl 4) -bor ($t.VSW -band 0x0F)
$d[11] = ((($t.HFP -shr 8) -band 3) -shl 6) -bor ((($t.HSW -shr 8) -band 3) -shl 4) -bor ((($t.VFP -shr 4) -band 3) -shl 2) -bor (($t.VSW -shr 4) -band 3)
$d[12] = $hs -band 0xFF
$d[13] = $vs -band 0xFF
$d[14] = ((($hs -shr 8) -band 0x0F) -shl 4) -bor (($vs -shr 8) -band 0x0F)
$d[15] = 0
$d[16] = 0
$d[17] = $t.Flags -band 0x1E
return ,$d
}

function Set-Checksum([byte[]]$b, [int]$s) {
$sum = 0
for ($i = $s; $i -lt $s + 127; $i++) { $sum += [int]$b[$i] }
$b[$s + 127] = [byte]((256 - ($sum % 256)) % 256)
}

# CEA extension without any resolutions: drops the video data blocks and detailed timings,
# keeps audio, HDMI, colorimetry and HDR blocks
function New-StrippedCea([byte[]]$e, [int]$s) {
$out = New-Object System.Collections.Generic.List[byte]
$out.Add(0x02)
$out.Add($e[$s + 1])
$out.Add(0)
$out.Add([byte]([int]$e[$s + 3] -band 0xF0))
$d = [int]$e[$s + 2]
if ([int]$e[$s + 1] -ge 3 -and $d -gt 4) {
$i = $s + 4
while ($i -lt $s + $d) {
$hdr = [int]$e[$i]
$tag = $hdr -shr 5
$len = $hdr -band 0x1F
$keep = $true
if ($tag -eq 2) { $keep = $false }
if ($tag -eq 7 -and $len -ge 1 -and @(13, 14, 15) -contains [int]$e[$i + 1]) { $keep = $false }
if ($keep) { for ($k = 0; $k -le $len; $k++) { $out.Add($e[$i + $k]) } }
$i += $len + 1
}
}
$out[2] = [byte]$out.Count
$blk = New-Object byte[] 128
$out.CopyTo($blk, 0)
Set-Checksum $blk 0
return ,$blk
}

# full override: base block with native + stretched timings (no established or standard timings),
# the original range limits and name, plus the stripped CEA block if the monitor has one
function New-OverrideEdid([byte[]]$orig, $native, $stretch) {
$base = New-Object byte[] 128
[Array]::Copy($orig, 0, $base, 0, 35)
for ($i = 38; $i -lt 54; $i++) { $base[$i] = 1 }
if (-not $native.HSize) { $native.HSize = [int]$orig[21] * 10; $native.VSize = [int]$orig[22] * 10 }
$stretch.HSize = $native.HSize
$stretch.VSize = $native.VSize
$d1 = New-DtdBytes $native
$d2 = New-DtdBytes $stretch
if (-not $d1 -or -not $d2) { return $null }
$descs = New-Object System.Collections.Generic.List[object]
$descs.Add($d1)
$descs.Add($d2)
foreach ($tag in 0xFD, 0xFC) {
foreach ($o in 54, 72, 90, 108) {
if ([int]$orig[$o] -eq 0 -and [int]$orig[$o + 1] -eq 0 -and [int]$orig[$o + 3] -eq $tag) {
if ($tag -eq 0xFD) {
$maxV = [int]$orig[$o + 6]
if (([int]$orig[$o + 4] -band 0x02) -ne 0) { $maxV += 255 }
if ($maxV -lt [math]::Floor($native.Rate)) { break }
}
$descs.Add((Get-Bytes $orig $o 18))
break
}
}
}
while ($descs.Count -lt 4) {
$dummy = New-Object byte[] 18
$dummy[3] = 0x10
$descs.Add($dummy)
}
for ($k = 0; $k -lt 4; $k++) { [Array]::Copy([byte[]]$descs[$k], 0, $base, 54 + 18 * $k, 18) }

$ext = $null
$blocks = [math]::Floor($orig.Length / 128)
for ($n = 1; $n -lt $blocks; $n++) {
if ($orig[$n * 128] -eq 0x02) { $ext = New-StrippedCea $orig ($n * 128); break }
}
if ($ext) { $base[126] = 1 } else { $base[126] = 0 }
Set-Checksum $base 0
if (-not $ext) { return ,$base }
$all = New-Object byte[] 256
[Array]::Copy($base, 0, $all, 0, 128)
[Array]::Copy($ext, 0, $all, 128, 128)
return ,$all
}

function Get-EdidName([byte[]]$e) {
foreach ($o in 54, 72, 90, 108) {
if ([int]$e[$o] -eq 0 -and [int]$e[$o + 1] -eq 0 -and [int]$e[$o + 3] -eq 0xFC) {
$chars = @()
for ($i = $o + 5; $i -lt $o + 18; $i++) { if ([int]$e[$i] -eq 0x0A) { break }; $chars += [char]$e[$i] }
return (-join $chars).Trim()
}
}
return ''
}

# present monitors (enabled or disabled) with the EDID Windows read from them
function Get-Monitors {
$r = @()
foreach ($m in @(Get-PnpDevice -Class Monitor -PresentOnly -ErrorAction SilentlyContinue)) {
$key = "HKLM:\SYSTEM\CurrentControlSet\Enum\$($m.InstanceId)\Device Parameters"
$edid = $null
try { $edid = [byte[]](Get-ItemProperty -LiteralPath $key -Name EDID -ErrorAction Stop).EDID } catch {}
if (-not $edid -or $edid.Length -lt 128) { continue }
$name = Get-EdidName $edid
if (-not $name) { $name = $m.FriendlyName }
$r += [pscustomobject]@{ InstanceId = $m.InstanceId; Key = $key; Edid = $edid; Name = $name }
}
return $r
}

# override values "0", "1", ... as base64, empty when there is none
function Get-EdidOverrideBackup([string]$key) {
$ov = Join-Path $key "EDID_OVERRIDE"
$r = @()
if (Test-Path -LiteralPath $ov) {
$p = Get-ItemProperty -LiteralPath $ov -ErrorAction SilentlyContinue
for ($i = 0; $i -lt 8; $i++) {
$v = $p.PSObject.Properties["$i"]
if (-not $v) { break }
$r += [Convert]::ToBase64String([byte[]]$v.Value)
}
}
return $r
}

function Set-EdidOverride([string]$key, [byte[]]$edid) {
$ov = Join-Path $key "EDID_OVERRIDE"
if (Test-Path -LiteralPath $ov) { Remove-Item -LiteralPath $ov -Recurse -Force -ErrorAction Stop }
New-Item -Path $ov -Force -ErrorAction Stop | Out-Null
for ($i = 0; $i -lt [math]::Floor($edid.Length / 128); $i++) {
New-ItemProperty -LiteralPath $ov -Name "$i" -PropertyType Binary -Value (Get-Bytes $edid ($i * 128) 128) -Force -ErrorAction Stop | Out-Null
}
}

# puts back whatever override existed before (none = removes ours)
function Restore-EdidOverride([string]$key, $backup) {
$ov = Join-Path $key "EDID_OVERRIDE"
Remove-Item -LiteralPath $ov -Recurse -Force -ErrorAction SilentlyContinue
$vals = @($backup | Where-Object { $_ })
if ($vals.Count) {
New-Item -Path $ov -Force | Out-Null
for ($i = 0; $i -lt $vals.Count; $i++) {
New-ItemProperty -LiteralPath $ov -Name "$i" -PropertyType Binary -Value ([Convert]::FromBase64String($vals[$i])) -Force | Out-Null
}
}
}

# restart the nvidia driver so it reads the EDID again (like CRU's restart64), false if Windows wants a reboot
function Restart-Gpu {
$reboot = $false
foreach ($g in @(Get-PnpDevice -Class Display -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -like 'PCI\VEN_10DE*' })) {
& "$env:SystemRoot\System32\pnputil.exe" /restart-device "$($g.InstanceId)" | Out-Null
if ($LASTEXITCODE -eq 3010) { $reboot = $true }
elseif ($LASTEXITCODE -ne 0) {
Disable-PnpDevice -InstanceId $g.InstanceId -Confirm:$false -ErrorAction SilentlyContinue
Start-Sleep -Seconds 2
Enable-PnpDevice -InstanceId $g.InstanceId -Confirm:$false -ErrorAction SilentlyContinue
}
}
Start-Sleep -Seconds 6
return (-not $reboot)
}

function Confirm-Keep([int]$seconds) {
while ([Console]::KeyAvailable) { [void][Console]::ReadKey($true) }
$end = (Get-Date).AddSeconds($seconds)
while ((Get-Date) -lt $end) {
$left = [math]::Ceiling(($end - (Get-Date)).TotalSeconds)
Write-Host ("`rScreen OK? Y = keep, any other key = undo ({0}s) " -f $left) -NoNewline
if ([Console]::KeyAvailable) {
$k = [Console]::ReadKey($true)
Write-Host ""
return ($k.Key -eq 'Y')
}
Start-Sleep -Milliseconds 200
}
Write-Host ""
return $false
}

function Open-NvidiaControlPanel {
$nvcpl = "$env:ProgramFiles\NVIDIA Corporation\Control Panel Client\nvcplui.exe"
if (Test-Path $nvcpl) { Start-Process $nvcpl }
else { Start-Process "shell:appsFolder\NVIDIACorp.NVIDIAControlPanel_56jybvy8sckqj!NVIDIACorp.NVIDIAControlPanel" -ErrorAction SilentlyContinue }
}

function Read-Config {
if (Test-Path $ConfigFile) { try { return (Get-Content $ConfigFile -Raw | ConvertFrom-Json) } catch {} }
return $null
}

# exe names to watch inside a game folder:
# the launcher's own exe (if known) + every *-Win64-Shipping.exe (Unreal games) and the Unreal
# bootstrap exe next to it (it starts a moment before the shipping exe, so the switch happens earlier),
# otherwise the biggest exe that is not a crash handler, installer, updater or anti-cheat
function Get-GameExes([string]$root, [string[]]$known) {
$skip = '(?i)(crash|unins|setup|installer|redist|dxsetup|dotnet|easyanticheat|battleye|anticheat|_eac|_be$|webhelper|cefprocess|update|prereq|bugreport|errorreport|reporter|launcherpatcher|touchup|cleanup)'
$found = @()
foreach ($k in $known) { if ($k) { $found += [IO.Path]::GetFileName($k) } }
if (Test-Path -LiteralPath $root) {
$exes = @(Get-ChildItem -LiteralPath $root -Filter *.exe -Recurse -Depth 4 -File -ErrorAction SilentlyContinue | Where-Object { $_.BaseName -notmatch $skip })
$shipping = @($exes | Where-Object { $_.Name -like '*-Win64-Shipping.exe' })
if ($shipping.Count) {
$top = $root.TrimEnd('\', '/')
$found += @($exes | Where-Object { $_.DirectoryName.TrimEnd('\', '/') -eq $top } | ForEach-Object { $_.Name })
$found += $shipping.Name
}
elseif ($found.Count -eq 0 -and $exes.Count) { $found += ($exes | Sort-Object Length -Descending | Select-Object -First 1).Name }
}
return @($found | Where-Object { $_ } | Select-Object -Unique)
}

# full path of an exe inside a game folder (for the shortcut icon / direct launch)
function Find-ExePath([string]$root, [string]$exeName) {
if (-not $exeName) { return $null }
$f = Get-ChildItem -LiteralPath $root -Filter $exeName -Recurse -Depth 4 -File -ErrorAction SilentlyContinue | Select-Object -First 1
if ($f) { return $f.FullName }
return $null
}

function New-Launch([string]$command, [string]$arguments, [string]$workDir) {
return [pscustomobject]@{ Command = $command; Arguments = $arguments; WorkingDir = $workDir }
}

function Get-InstalledGames {
$list = New-Object System.Collections.Generic.List[object]
$drives = @([IO.DriveInfo]::GetDrives() | Where-Object { $_.DriveType -eq 'Fixed' -and $_.IsReady })

# $launch: how the shortcut starts the game; without one it starts the game exe directly
function Add-Game($name, $source, $root, $known, $launch) {
if (-not $name -or -not $root) { return }
$name = ($name -replace ('[' + [char]0x2122 + [char]0x00AE + [char]0x00A9 + ']'), '').Trim()
$root = ($root -replace '/', '\').TrimEnd('\')
if (-not (Test-Path -LiteralPath $root)) { return }
foreach ($g in $list) { if ($g.Root -eq $root -or $g.Name -eq $name) { return } }
$exes = @(Get-GameExes $root @($known))
if ($exes.Count -eq 0) { return }
$icon = $null
foreach ($k in @($known)) { if ($k -and (Test-Path -LiteralPath $k)) { $icon = $k; break } }
if (-not $icon) { $icon = Find-ExePath $root $exes[0] }
# riot games refuse to start from their own exe ("launch from the Riot Client"), never fall back to it
if (-not $launch -and ($source -match '(?i)riot' -or $root -match '(?i)\\Riot Games\\')) { $launch = Get-RiotLaunchFromRoot $root }
if (-not $launch -and $icon) { $launch = New-Launch $icon '' (Split-Path $icon) }
$list.Add([pscustomobject]@{ Name = $name; Source = $source; Root = $root; Exes = $exes; Icon = $icon; Launch = $launch })
}

# riot (launched through the riot client, like the play button)
$riotClient = $null
$installs = Join-Path $env:ProgramData "Riot Games\RiotClientInstalls.json"
if (Test-Path -LiteralPath $installs) {
try {
$ri = Get-Content -LiteralPath $installs -Raw | ConvertFrom-Json
foreach ($c in @($ri.rc_default, $ri.rc_live)) {
if ($c) { $c = $c -replace '/', '\'; if (Test-Path -LiteralPath $c) { $riotClient = $c; break } }
}
} catch {}
}
# also from the riot uninstall entries and the riotclient:// protocol handler
$uninstallKeys = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*'
$riotStrings = @(Get-ItemProperty -Path $uninstallKeys -ErrorAction SilentlyContinue | Where-Object { $_.UninstallString -match '(?i)RiotClientServices\.exe' } | ForEach-Object { $_.UninstallString })
$proto = Get-ItemProperty -LiteralPath "Registry::HKEY_CLASSES_ROOT\riotclient\shell\open\command" -ErrorAction SilentlyContinue
if ($proto -and $proto.'(default)') { $riotStrings += $proto.'(default)' }
if (-not $riotClient) {
foreach ($str in $riotStrings) {
$m = [regex]::Match($str, '(?i)"?([a-z]:[^"]*?RiotClientServices\.exe)')
if ($m.Success -and (Test-Path -LiteralPath $m.Groups[1].Value)) { $riotClient = $m.Groups[1].Value; break }
}
}
if (-not $riotClient) {
foreach ($d in $drives) {
$c = Join-Path $d.RootDirectory.FullName "Riot Games\Riot Client\RiotClientServices.exe"
if (Test-Path -LiteralPath $c) { $riotClient = $c; break }
}
}

# with the riot client found: launch the product directly (same as pressing play);
# without it: the shortcut only sets the resolution, then you press play yourself
function Get-RiotLaunch([string]$product, [string]$patchline) {
if (-not $riotClient) { return (New-Launch '' '' '') }
return New-Launch $riotClient ("--launch-product={0} --launch-patchline={1}" -f $product, $patchline) ''
}

# product id from the install folder: ...\VALORANT\live -> valorant / live
function Get-RiotLaunchFromRoot([string]$root) {
$leaf = Split-Path $root -Leaf
$patchline = 'live'
$folder = $leaf
if ($leaf -match '^(?i)(live|pbe)$') { $patchline = $leaf.ToLower(); $folder = Split-Path (Split-Path $root -Parent) -Leaf }
$product = ($folder.ToLower() -replace '\s+', '_')
if ($product -eq 'lor') { $product = 'bacon' }
return Get-RiotLaunch $product $patchline
}
Get-ChildItem -LiteralPath (Join-Path $env:ProgramData "Riot Games\Metadata") -Directory -ErrorAction SilentlyContinue | ForEach-Object {
$yaml = Get-ChildItem -LiteralPath $_.FullName -Filter "*.product_settings.yaml" -ErrorAction SilentlyContinue | Select-Object -First 1
if ($yaml) {
$m = [regex]::Match((Get-Content -LiteralPath $yaml.FullName -Raw), 'product_install_full_path:\s*"?([^"\r\n]+)"?')
if ($m.Success) {
$parts = $_.Name.Split('.')
$id = $parts[0]
$patchline = 'live'
if ($parts.Count -gt 1) { $patchline = $parts[1] }
$riotName = $id
if ($id -eq 'valorant') { $riotName = 'VALORANT' }
elseif ($id -eq 'league_of_legends') { $riotName = 'League of Legends' }
elseif ($id -eq 'bacon') { $riotName = 'Legends of Runeterra' }
Add-Game $riotName 'Riot' $m.Groups[1].Value.Trim() $null (Get-RiotLaunch $id $patchline)
}
}
}
foreach ($d in $drives) { Add-Game 'VALORANT' 'Riot' (Join-Path $d.RootDirectory.FullName "Riot Games\VALORANT\live") $null (Get-RiotLaunch 'valorant' 'live') }

# steam
$steam = $null
foreach ($k in 'HKCU:\Software\Valve\Steam', 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam') {
$p = Get-ItemProperty -Path $k -ErrorAction SilentlyContinue
if ($p -and $p.SteamPath) { $steam = $p.SteamPath; break }
if ($p -and $p.InstallPath) { $steam = $p.InstallPath; break }
}
if ($steam) {
$steam = $steam -replace '/', '\'
$libs = @($steam)
$vdf = Join-Path $steam "steamapps\libraryfolders.vdf"
if (Test-Path -LiteralPath $vdf) {
foreach ($m in [regex]::Matches((Get-Content -LiteralPath $vdf -Raw), '"path"\s+"([^"]+)"')) { $libs += ($m.Groups[1].Value -replace '\\\\', '\') }
}
foreach ($lib in @($libs | Select-Object -Unique)) {
Get-ChildItem -LiteralPath (Join-Path $lib "steamapps") -Filter "appmanifest_*.acf" -ErrorAction SilentlyContinue | ForEach-Object {
$acf = Get-Content -LiteralPath $_.FullName -Raw
$steamName = [regex]::Match($acf, '"name"\s+"([^"]+)"').Groups[1].Value
$dir = [regex]::Match($acf, '"installdir"\s+"([^"]+)"').Groups[1].Value
$appid = [regex]::Match($acf, '"appid"\s+"(\d+)"').Groups[1].Value
if ($steamName -and $dir -and $steamName -notmatch '(?i)redistributable|steam linux runtime|proton|steamvr|steamworks') {
$launch = $null
if ($appid) { $launch = New-Launch "steam://rungameid/$appid" '' '' }
Add-Game $steamName 'Steam' (Join-Path $lib "steamapps\common\$dir") $null $launch
}
}
}
}

# epic
Get-ChildItem -LiteralPath (Join-Path $env:ProgramData "Epic\EpicGamesLauncher\Data\Manifests") -Filter *.item -ErrorAction SilentlyContinue | ForEach-Object {
try { $j = Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json } catch { return }
if ($j.bIsApplication -eq $false) { return }
if ($j.AppCategories -and (@($j.AppCategories) -notcontains 'games')) { return }
$known = $null
if ($j.LaunchExecutable -and $j.InstallLocation) { $known = Join-Path $j.InstallLocation $j.LaunchExecutable }
$launch = $null
if ($j.CatalogNamespace -and $j.CatalogItemId -and $j.AppName) {
$launch = New-Launch ("com.epicgames.launcher://apps/{0}%3A{1}%3A{2}?action=launch&silent=true" -f $j.CatalogNamespace, $j.CatalogItemId, $j.AppName) '' ''
} elseif ($j.AppName) {
$launch = New-Launch ("com.epicgames.launcher://apps/{0}?action=launch&silent=true" -f $j.AppName) '' ''
}
Add-Game $j.DisplayName 'Epic' $j.InstallLocation $known $launch
}

# gog
Get-ChildItem "HKLM:\SOFTWARE\WOW6432Node\GOG.com\Games" -ErrorAction SilentlyContinue | ForEach-Object {
$p = Get-ItemProperty -LiteralPath $_.PSPath -ErrorAction SilentlyContinue
if ($p) { Add-Game $p.gameName 'GOG' $p.path $p.exe $null }
}

# ea app, battle.net, ubisoft connect, rockstar and other publishers (from installed programs)
$publishers = '(?i)electronic arts|blizzard|ubisoft|rockstar|activision|bethesda|2k games|square enix|bandai namco|cd projekt|krafton|capcom|sega|warner bros|mihoyo|hoyoverse|cognosphere|nexon|garena|riot games'
$notGames = '(?i)launcher|battle\.net|ea app|origin|uplay|ubisoft connect|vanguard|redistributable|runtime|anti-?cheat|easyanticheat|battleye|desktop|social club|overlay|helper|driver|directx'
$uninstall = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*'
Get-ItemProperty -Path $uninstall -ErrorAction SilentlyContinue | Where-Object {
$_.DisplayName -and $_.InstallLocation -and $_.Publisher -match $publishers -and $_.DisplayName -notmatch $notGames
} | ForEach-Object {
# riot entries carry the product id in their uninstall command
$launch = $null
$um = [regex]::Match([string]$_.UninstallString, '--uninstall-product=([^\s"]+)\s+--uninstall-patchline=([^\s"]+)')
if ($um.Success) { $launch = Get-RiotLaunch $um.Groups[1].Value $um.Groups[2].Value }
Add-Game $_.DisplayName $_.Publisher $_.InstallLocation $null $launch
}

# xbox / game pass
foreach ($d in $drives) {
Get-ChildItem -LiteralPath (Join-Path $d.RootDirectory.FullName "XboxGames") -Directory -ErrorAction SilentlyContinue | ForEach-Object {
Add-Game $_.Name 'Xbox' (Join-Path $_.FullName "Content") $null $null
}
}

# roblox (official, bloxstrap, fishstrap)
foreach ($base in "$env:LOCALAPPDATA\Roblox\Versions", "$env:LOCALAPPDATA\Bloxstrap\Versions", "$env:LOCALAPPDATA\Fishstrap\Versions", "${env:ProgramFiles(x86)}\Roblox\Versions") {
$rb = Get-ChildItem -LiteralPath $base -Filter "RobloxPlayerBeta.exe" -Recurse -Depth 1 -File -ErrorAction SilentlyContinue | Select-Object -First 1
if ($rb) { Add-Game 'Roblox' 'Roblox' $rb.DirectoryName $rb.FullName $null; break }
}

return @($list | Sort-Object Name)
}

function Select-ExeManually {
Add-Type -AssemblyName System.Windows.Forms
$dialog = New-Object System.Windows.Forms.OpenFileDialog
$dialog.Filter = "Programs (*.exe)|*.exe"
$dialog.Multiselect = $true
$owner = New-Object System.Windows.Forms.Form -Property @{ TopMost = $true }
$result = $dialog.ShowDialog($owner)
$owner.Dispose()
if ($result -ne [System.Windows.Forms.DialogResult]::OK) { return @() }
return @($dialog.FileNames | ForEach-Object {
[pscustomobject]@{
Name = [IO.Path]::GetFileNameWithoutExtension($_)
Source = 'Manual'
Root = (Split-Path $_)
Exes = @([IO.Path]::GetFileName($_))
Icon = $_
Launch = (New-Launch $_ '' (Split-Path $_))
}
})
}

# $script:WantToggle is set when the user types 0 (desktop ON / OFF shortcuts)
$script:WantToggle = $false

# Clears the screen and shows the setup title, current setup info, and the current step title
$script:SetupInfo = ""
function Show-Header([string]$title) {
Clear-Host
Write-Host "Stretched Resolution: Setup`n" -ForegroundColor Cyan
if ($script:SetupInfo) { Write-Host $script:SetupInfo -ForegroundColor DarkGray; Write-Host "" }
if ($title) { Write-Host $title -ForegroundColor Yellow; Write-Host "" }
}

function Select-Games {
    Show-Header "Choose games"
    $found = @(Get-InstalledGames)
    Write-Host "  0. Desktop shortcuts: Stretched ON / OFF (no game watcher)" -ForegroundColor Cyan
    if ($found.Count -eq 0) { Write-Host "No games found, press M to pick the game exe yourself." -ForegroundColor Yellow }
    for ($i = 0; $i -lt $found.Count; $i++) {
        Write-Host ("{0,3}. {1}  [{2}]" -f ($i + 1), $found[$i].Name, $found[$i].Source)
    }
    Write-Host "`nType numbers separated by commas (e.g. 1,3), A = all, M = pick an exe yourself"
    while ($true) {
        $script:WantToggle = $false
        $in = Read-Host "Games [Enter = 0]"
        $picked = @()
        if ([string]::IsNullOrWhiteSpace($in) -or $in.Trim() -eq '0') {
            $script:WantToggle = $true
        } elseif ($in.Trim() -match '^[Aa]$') {
            $picked = $found
        } else {
            $ok = $true
            foreach ($t in @($in -split '[,\s]+' | Where-Object { $_ })) {
                if ($t -eq '0') { $script:WantToggle = $true }
                elseif ($t -match '^[Mm]$') { $picked += @(Select-ExeManually) }
                elseif ($t -match '^\d+$' -and [int]$t -ge 1 -and [int]$t -le $found.Count) { $picked += $found[[int]$t - 1] }
                else { $ok = $false }
            }
            if (-not $ok) { Write-Host "Invalid input." -ForegroundColor Red; continue }
        }
        if ($picked.Count -or $script:WantToggle) { return $picked }
    }
}

# Opens NVIDIA Control Panel and shows the Full-screen scaling steps, then waits for the user to confirm
# Note: NVIDIA does not provide a stable way to set Scaling from the script, so this step stays manual
function Show-NvidiaFullscreenGuide {
Write-Host "`nNVIDIA Control Panel: set Full-screen scaling" -ForegroundColor Yellow
Write-Host "1. Change resolution > Scaling: Full-screen"
Write-Host "2. Perform scaling on: GPU"
Write-Host "3. Tick 'Override the scaling mode set by games and programs'"
Write-Host "4. Apply"
Write-Host ""
Write-Host "Opening NVIDIA Control Panel..." -ForegroundColor Cyan
Open-NvidiaControlPanel
Start-Sleep -Seconds 2
Read-Host "Press Enter after you apply the settings in NVIDIA Control Panel"
}

        Write-Host "1. Stretched Resolution: Setup (Recommended)"
        Write-Host "2. Stretched Resolution: Default`n"
        while ($true) {
        $choice = Read-Host " "
        if ($choice -match '^[1-2]$') {
        switch ($choice) {
        1 {

Clear-Host

Write-Host "Stretched Resolution: Setup`n"

# nvidia 64-bit driver required
if (-not [Environment]::Is64BitProcess -or -not (Test-Path "$env:SystemRoot\System32\nvapi64.dll")) {
Write-Host "NVIDIA driver not found (nvapi64.dll)." -ForegroundColor Red
Pause
exit
}

# stop an older watcher so it does not switch resolution during setup
Stop-Watcher
[Disp]::Reset() | Out-Null

# native resolution: the saved desktop mode, unless it looks stretched (narrower than 16:10),
# then the largest listed mode; refresh rate is the highest the native mode supports
$saved = [Disp]::Get(-2)
if ($saved -and $saved[1] -gt 0 -and ($saved[0] / [double]$saved[1]) -ge 1.55) {
$nativeW = $saved[0]
$nativeH = $saved[1]
} else {
$largest = [Disp]::Largest()
$nativeW = $largest[0]
$nativeH = $largest[1]
}
$hz = [Disp]::BestHz($nativeW, $nativeH, 0)
if ($hz -le 0 -and $saved) { $hz = $saved[2] }

# recommended: the 1568x1080 shape scaled to the native height, width kept to a multiple of 8
$recH = $nativeH
$recW = [int]([math]::Round($nativeH * 1568 / 1080 / 8) * 8)

Write-Host ("Native: {0}x{1} @ {2}Hz`n" -f $nativeW, $nativeH, $hz)
Write-Host ("1. Resolution: {0} x {1} (Recommended)" -f $recW, $recH)
Write-Host "2. Resolution: Custom`n"
while ($true) {
$res = Read-Host " "
if ($res -eq '1') {
$w = $recW
$h = $recH
break
}
if ($res -eq '2') {
$w = Read-Number "Width" $recW
$h = Read-Number "Height" $recH
if ($w -lt 640 -or $h -lt 480 -or $w -gt $nativeW -or $h -gt $nativeH) {
Write-Host ("Pick a size between 640x480 and {0}x{1}" -f $nativeW, $nativeH) -ForegroundColor Red
continue
}
break
}
Write-Host "Invalid input. Please select a valid option (1-2)."
}

# Keep the setup info visible at the top of the screen after each step
$script:SetupInfo = ("Native: {0}x{1} @ {2}Hz   |   Resolution: {3}x{4}" -f $nativeW, $nativeH, $hz, $w, $h)

# games (and/or the ON / OFF shortcuts when 0 is chosen)
$selected = @(Select-Games)
$wantToggle = [bool]$script:WantToggle
$games = @($selected | ForEach-Object { $_.Exes } | Where-Object { $_ } | Select-Object -Unique)
$gameNames = @($selected | ForEach-Object { $_.Name } | Select-Object -Unique)

# Summary of the selection before the setup starts
$summary = @()
if ($gameNames.Count) { $summary += "Games: " + ($gameNames -join ", ") }
if ($wantToggle) { $summary += "Desktop ON / OFF shortcuts: yes" }
if ($games.Count) { $summary += "Watching: " + ($games -join ", ") } else { $summary += "Game watcher: off (shortcuts only)" }
Show-Header ($summary -join "`n")

# settings from an earlier setup
$old = Read-Config
$disabledMonitors = @()
$oldShortcuts = @()
$edidKey = $null
$edidBackup = @()
$edidOriginal = $null
if ($old) {
$disabledMonitors = @($old.DisabledMonitors | Where-Object { $_ })
$oldShortcuts = @($old.Shortcuts | Where-Object { $_ })
if ($old.EdidKey) {
$edidKey = [string]$old.EdidKey
$edidBackup = @($old.EdidBackup | Where-Object { $_ })
$edidOriginal = [string]$old.EdidOriginal
}
}

New-Item -Path $Dir -ItemType Directory -Force | Out-Null

# undo the Windows scaling values older versions of this script changed
if ($old) {
$oldScaling = @($old.ScalingBackup | Where-Object { $_ })
if ($oldScaling.Count) {
Write-Host "`nRestoring the Windows scaling values..."
foreach ($b in $oldScaling) {
Set-ItemProperty -Path ("Registry::" + $b.Path) -Name "Scaling" -Value ([int]$b.Value) -Type DWord -ErrorAction SilentlyContinue
}
}
}

# remove every NVIDIA custom resolution, the stretched one becomes a monitor resolution instead
Write-Host "`nRemoving NVIDIA custom resolutions..."
try {
if ([Nv]::Init() -eq 0) {
$n = [Nv]::DeleteAll([Nv]::PrimaryDisplay())
if ($n -ge 0) { Write-Host "Removed: $n" } else { Write-Host "Some could not be removed, delete them in NVIDIA Control Panel > Change resolution > Customize." -ForegroundColor Yellow }
}
} catch {
Write-Host $_.Exception.Message -ForegroundColor Yellow
}

# disable monitors in device manager (valorant only accepts the stretched resolution this way)
Write-Host "`nDisabling monitors in Device Manager..."
$monitors = @(Get-PnpDevice -Class Monitor -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'OK' })
foreach ($m in $monitors) {
try {
Disable-PnpDevice -InstanceId $m.InstanceId -Confirm:$false -ErrorAction Stop
if ($disabledMonitors -notcontains $m.InstanceId) { $disabledMonitors += $m.InstanceId }
Write-Host "- $($m.FriendlyName)"
} catch {
Write-Host "- Failed: $($m.FriendlyName)" -ForegroundColor Yellow
}
}
if ($monitors.Count -eq 0) { Write-Host "- Already disabled" }
Start-Sleep -Seconds 3

# EDID override: the monitor reports only native + stretched
Write-Host ("`nSetting the monitor resolutions to {0}x{1} and {2}x{3} only (EDID override)..." -f $nativeW, $nativeH, $w, $h)
$edidOk = $false
$needReboot = $false
try {
$mons = @(Get-Monitors)
if ($mons.Count -eq 0) { throw "No monitor EDID found in the registry." }

# the original EDID: the one saved by an earlier setup for that monitor, else what Windows read
$scored = @(foreach ($m in $mons) {
$src = $m.Edid
if ($edidKey -eq $m.Key -and $edidOriginal) { $src = [Convert]::FromBase64String($edidOriginal) }
$nt = Select-NativeTiming (Get-EdidTimings $src) $nativeW $nativeH $hz
[pscustomobject]@{ Mon = $m; Src = $src; Native = $nt }
})

# the monitor that runs the native resolution at the native refresh rate
$pick = $null
$match = @($scored | Where-Object { $_.Native -and [math]::Abs($_.Native.Rate - $hz) -le 1.5 })
if ($match.Count -eq 1) { $pick = $match[0] }
elseif ($scored.Count -eq 1) { $pick = $scored[0] }
else {
Write-Host ""
for ($i = 0; $i -lt $scored.Count; $i++) { Write-Host ("{0}. {1}  ({2})" -f ($i + 1), $scored[$i].Mon.Name, $scored[$i].Mon.InstanceId) }
while (-not $pick) {
$sel = Read-Host "Monitor for the stretched resolution"
if ($sel -match '^\d+$' -and [int]$sel -ge 1 -and [int]$sel -le $scored.Count) { $pick = $scored[[int]$sel - 1] }
}
}
Write-Host ("Monitor: " + $pick.Mon.Name)

$native = $pick.Native
if (-not $native -or [math]::Abs($native.Rate - $hz) -gt 1.5) { $native = Get-CvtTiming $nativeW $nativeH $hz }
if (-not $native) { throw ("No {0}x{1} @ {2}Hz timing found for this monitor." -f $nativeW, $nativeH, $hz) }
$stretch = New-StretchTiming $native $w $h
$newEdid = New-OverrideEdid $pick.Src $native $stretch
if (-not $newEdid) { throw "The timing does not fit in an EDID descriptor." }
Write-Host ("Native : {0}x{1} @ {2:0.000}Hz, pixel clock {3:0.00} MHz" -f $native.HA, $native.VA, $native.Rate, ($native.Pclk / 100.0))
Write-Host ("Stretch: {0}x{1} @ {2:0.000}Hz, pixel clock {3:0.00} MHz" -f $stretch.HA, $stretch.VA, $stretch.Rate, ($stretch.Pclk / 100.0))

# back up an override that was there before this script (CRU for example), never our own
if ($edidKey -ne $pick.Mon.Key) {
$edidBackup = @(Get-EdidOverrideBackup $pick.Mon.Key)
$edidOriginal = [Convert]::ToBase64String($pick.Src)
}
$edidKey = $pick.Mon.Key

Set-EdidOverride $edidKey $newEdid
Write-Host "Restarting the graphics driver, the screen goes black for a few seconds..." -ForegroundColor Yellow
if (Restart-Gpu) {
if (Confirm-Keep 20) {
$edidOk = $true
} else {
Restore-EdidOverride $edidKey $edidBackup
Restart-Gpu | Out-Null
Write-Host "Undone." -ForegroundColor Yellow
}
} else {
$edidOk = $true
$needReboot = $true
}
} catch {
Write-Host $_.Exception.Message -ForegroundColor Red
}

# with the override in place the resolution must show up in the normal list.
# if it does not while the monitors are disabled, the driver ignores the override for a disabled monitor:
# turn them back on (the stretched resolution is a real monitor resolution now, the trick is not needed)
if ($edidOk -and -not $needReboot -and [Disp]::BestHz($w, $h, $hz, $false) -le 0 -and $disabledMonitors.Count) {
Write-Host "`nNot listed with the monitors disabled, turning them back on..." -ForegroundColor Yellow
foreach ($id in $disabledMonitors) { Enable-PnpDevice -InstanceId $id -Confirm:$false -ErrorAction SilentlyContinue }
$disabledMonitors = @()
Start-Sleep -Seconds 3
Restart-Gpu | Out-Null
}

# fallback when the override could not be used: NVIDIA Control Panel custom resolution
if (-not $edidOk -and [Disp]::BestHz($w, $h, $hz, $false) -le 0) {
Write-Host ("`nCreate {0}x{1} in NVIDIA Control Panel instead:" -f $w, $h) -ForegroundColor Yellow
Write-Host "1. Change resolution > Customize > tick 'Enable resolutions not exposed by the display'"
Write-Host ("   > Create Custom Resolution > {0} x {1}, {2}Hz > Test > Yes" -f $w, $h, $hz)
Write-Host "2. Adjust desktop size and position > Full-screen, Perform scaling on: GPU,"
Write-Host "   tick 'Override the scaling mode set by games and programs' > Apply"
Open-NvidiaControlPanel
Read-Host "`nPress Enter when done"
Start-Sleep -Seconds 2
}

$foundHz = [Disp]::BestHz($w, $h, $hz, $false)
if ($needReboot) {
Write-Host "`nWindows needs a restart before the new monitor resolutions show up." -ForegroundColor Yellow
} elseif ($foundHz -gt 0) {
Write-Host ("`n{0}x{1} @ {2}Hz is a normal resolution now." -f $w, $h, $foundHz) -ForegroundColor Green
} else {
Write-Host ("`n{0}x{1} is still not in the normal list. Restart the PC and run Setup again." -f $w, $h) -ForegroundColor Yellow
}

# keep the desktop at native resolution, the watcher only switches while the game runs
[Disp]::Set($nativeW, $nativeH, [Disp]::BestHz($nativeW, $nativeH, $hz), $true) | Out-Null

# desktop shortcuts: remove the ones from an earlier setup first
foreach ($s in $oldShortcuts) { Remove-Item -LiteralPath $s -Force -ErrorAction SilentlyContinue }
$desktop = [Environment]::GetFolderPath('Desktop')
$shell = New-Object -ComObject WScript.Shell
$psExe = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
$launches = @()
$shortcuts = @()

# game shortcuts: switch first, then start the game
foreach ($g in $selected) {
if (-not $g.Launch) { continue }
$index = $launches.Count
$launches += $g.Launch
$lnkPath = Join-Path $desktop (($g.Name -replace '[\\/:*?"<>|]', '') + " (Stretched).lnk")
$lnk = $shell.CreateShortcut($lnkPath)
$lnk.TargetPath = $psExe
$lnk.Arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$LaunchFile`" -Index $index"
$lnk.WindowStyle = 7
if ($g.Icon) { $lnk.IconLocation = "$($g.Icon),0" }
$lnk.Save()
$shortcuts += $lnkPath
}

# ON / OFF shortcuts (toggle mode) with display icons
if ($wantToggle) {
    # icon source: file,index (index can be changed if you prefer another icon)
    $toggleIcons = @{
    'On'  = "$env:SystemRoot\System32\imageres.dll,-109"
    'Off' = "$env:SystemRoot\System32\imageres.dll,-109"
       }
    foreach ($act in 'On', 'Off') {
        $lnkPath = Join-Path $desktop ("Stretched " + $act.ToUpper() + ".lnk")
        $lnk = $shell.CreateShortcut($lnkPath)
        $lnk.TargetPath = $psExe
        $lnk.Arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$ToggleFile`" -Action $act"
        $lnk.WindowStyle = 7
        $lnk.IconLocation = $toggleIcons[$act]
        $lnk.Save()
        $shortcuts += $lnkPath
    }
}

# save config
$config = [ordered]@{
Width = $w
Height = $h
Hz = $hz
NativeWidth = $nativeW
NativeHeight = $nativeH
Games = $games
GameNames = $gameNames
ToggleShortcuts = $wantToggle
DisabledMonitors = $disabledMonitors
ScalingBackup = @()
CreatedCustom = $false
EdidKey = $edidKey
EdidBackup = @($edidBackup)
EdidOriginal = $edidOriginal
Launch = $launches
Shortcuts = $shortcuts
}
$config | ConvertTo-Json -Depth 5 | Set-Content -Path $ConfigFile -Encoding ASCII
Set-Content -Path $CsFile -Value $DisplayCs -Encoding ASCII
Set-Content -Path $LaunchFile -Value $LaunchPs -Encoding ASCII
Set-Content -Path $ToggleFile -Value $TogglePs -Encoding ASCII

if ($games.Count) {
# watcher: run at logon, hidden, with admin rights (needed for the process start trace)
Set-Content -Path $WatcherFile -Value $WatcherPs -Encoding ASCII
$user = "$env:USERDOMAIN\$env:USERNAME"
$action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$WatcherFile`""
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
$principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
Start-ScheduledTask -TaskName $TaskName
} else {
# shortcuts only: no watcher, remove any task from an earlier setup
Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
}

# Final result
Show-Header "Done"
if ($gameNames.Count) {
Write-Host ("Done. {0} will switch to {1}x{2} on launch and back to {3}x{4} on exit." -f ($gameNames -join ", "), $w, $h, $nativeW, $nativeH) -ForegroundColor Green
} else {
Write-Host ("Done. No game watcher. Desktop shortcuts: {0}x{1} / {2}x{3}." -f $w, $h, $nativeW, $nativeH) -ForegroundColor Green
}
if ($shortcuts.Count) {
Write-Host "`nDesktop shortcuts:" -ForegroundColor Green
for ($i = 0; $i -lt $launches.Count; $i++) {
$cmd = [string]$launches[$i].Command
$how = "starts the game"
if (-not $cmd) { $how = "sets the resolution only, then press Play yourself" }
elseif ($cmd -match '(?i)RiotClientServices') { $how = "opens it through Riot Client" }
elseif ($cmd -like 'steam://*') { $how = "opens it through Steam" }
elseif ($cmd -like 'com.epicgames*') { $how = "opens it through Epic" }
Write-Host ("- {0}: {1}" -f [IO.Path]::GetFileNameWithoutExtension($shortcuts[$i]), $how) -ForegroundColor Green
}
if ($wantToggle) {
Write-Host "- Stretched ON: switches to the stretched resolution" -ForegroundColor Green
Write-Host "- Stretched OFF: switches back to native" -ForegroundColor Green
}
}
if ($needReboot) { Write-Host "`nRestart your PC to finish." -ForegroundColor Green }

Show-NvidiaFullscreenGuide
Pause
exit

          }
        2 {

Clear-Host

Write-Host "Stretched Resolution: Default..."

$old = Read-Config

# stop and remove the watcher
Stop-Watcher
Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
[Disp]::Reset() | Out-Null

# enable monitors in device manager
$ids = @()
if ($old) { $ids = @($old.DisabledMonitors | Where-Object { $_ }) }
Get-PnpDevice -Class Monitor -ErrorAction SilentlyContinue |
Where-Object { $_.ConfigManagerErrorCode -eq 22 -or $ids -contains $_.InstanceId } |
ForEach-Object { Enable-PnpDevice -InstanceId $_.InstanceId -Confirm:$false -ErrorAction SilentlyContinue }
Start-Sleep -Seconds 3

# restore scaling values
if ($old) {
foreach ($b in @($old.ScalingBackup | Where-Object { $_ })) {
Set-ItemProperty -Path ("Registry::" + $b.Path) -Name "Scaling" -Value ([int]$b.Value) -Type DWord -ErrorAction SilentlyContinue
}
}

# delete the custom resolution only if this script created it
if ($old -and $old.CreatedCustom -and (Test-Path "$env:SystemRoot\System32\nvapi64.dll")) {
if (Remove-CustomResolution ([int]$old.Width) ([int]$old.Height) ([int]$old.Hz)) { Write-Host "Custom resolution removed." }
else { Write-Host "Could not remove the custom resolution, remove it in NVIDIA Control Panel." -ForegroundColor Yellow }
}

# remove the EDID override (or put back the one that was there before) and reload the driver
if ($old -and $old.EdidKey) {
Write-Host "Restoring the monitor resolutions (EDID)..."
Restore-EdidOverride ([string]$old.EdidKey) @($old.EdidBackup | Where-Object { $_ })
Write-Host "Restarting the graphics driver, the screen goes black for a few seconds..." -ForegroundColor Yellow
if (-not (Restart-Gpu)) { Write-Host "Restart the PC to finish." -ForegroundColor Yellow }
}

# back to native resolution
if ($old -and $old.NativeWidth) {
$nw = [int]$old.NativeWidth
$nh = [int]$old.NativeHeight
[Disp]::Set($nw, $nh, [Disp]::BestHz($nw, $nh, [int]$old.Hz), $true) | Out-Null
}

# remove the desktop shortcuts (game ones and ON / OFF)
if ($old) { foreach ($s in @($old.Shortcuts | Where-Object { $_ })) { Remove-Item -LiteralPath $s -Force -ErrorAction SilentlyContinue } }

Remove-Item -Path $Dir -Recurse -Force -ErrorAction SilentlyContinue

Write-Host "`nDone. Restart your PC so the scaling change applies." -ForegroundColor Green
Pause
exit

          }
        } } else { Write-Host "Invalid input. Please select a valid option (1-2)." } }
