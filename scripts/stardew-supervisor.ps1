# 星露谷挂机守护：游戏/agent 掉了就拉起来，状态卡死就救
# 用法：powershell -NoProfile -ExecutionPolicy Bypass -File stardew-supervisor.ps1
param(
    [int]$CheckSec = 120,
    [int]$StaleSec = 240,
    [string]$GamePath = 'D:\steam\steamapps\common\Stardew Valley',
    [string]$AgentDir = 'D:\live\deepseek-live\stardew-mod\agent'
)

$log = 'D:\live\logs\supervisor.log'
$state = Join-Path $GamePath 'Mods\WhalePlayer\player_state.json'
$py = 'D:\gsv_rocm_gpu\venv\Scripts\python.exe'

function Log($m) {
    $line = "[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), $m
    Add-Content -Path $log -Value $line -Encoding UTF8
    Write-Host $line
}

# 窗口拉到前台（防失焦暂停）
$code = @'
using System;using System.Text;using System.Runtime.InteropServices;
public class SupW {
 [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
 [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
 [DllImport("user32.dll")] public static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
 public delegate bool EP(IntPtr h, IntPtr l);
 [DllImport("user32.dll")] public static extern bool EnumWindows(EP cb, IntPtr l);
 [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
 [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
 public struct RECT { public int Left, Top, Right, Bottom; }
 public static string Pin(uint pid) {
   var h = Find(pid); if (h == IntPtr.Zero) return "no-window";
   RECT r; GetWindowRect(h, out r);
   SetWindowPos(h, IntPtr.Zero, 0, 0, r.Right - r.Left, r.Bottom - r.Top, 0x44);
   return "pinned";
 }
 public static IntPtr Find(uint pid){ IntPtr f=IntPtr.Zero; EnumWindows((h,l)=>{ uint p; GetWindowThreadProcessId(h,out p); if(p==pid){ var sb=new StringBuilder(256); GetWindowText(h,sb,256); if(sb.ToString().Contains("Stardew")){ f=h; return false; } } return true; }, IntPtr.Zero); return f; }
}
'@
if (-not ('SupW' -as [type])) { Add-Type -TypeDefinition $code | Out-Null }

function StartGame {
    Log '游戏没在跑 → 启动'
    Start-Process -FilePath (Join-Path $GamePath 'StardewModdingAPI.exe') -WorkingDirectory $GamePath `
        -RedirectStandardOutput 'D:\live\logs\smapi-overnight.out.log' `
        -RedirectStandardError 'D:\live\logs\smapi-overnight.err.log'
    Start-Sleep -Seconds 45
    $pr = Get-Process StardewModdingAPI -ErrorAction SilentlyContinue
    if ($pr) { [void][SupW]::Pin([uint32]$pr[0].Id); Log '窗口固定到左上角 (0,0)' }
}

function StartAgent {
    Log 'agent 没在跑 → 启动'
    $env:STARDEW_LLM_PLAN = '1'
    $env:STARDEW_LLM_MODEL = 'qwen25-7b-local:latest'
    $env:PYTHONIOENCODING = 'utf-8'
    Start-Process -FilePath $py -ArgumentList 'stardew_agent.py','--loop','--rounds','2000','--interval','20' `
        -WorkingDirectory $AgentDir `
        -RedirectStandardOutput 'D:\live\logs\agent-overnight.out.log' `
        -RedirectStandardError 'D:\live\logs\agent-overnight.err.log' `
        -WindowStyle Hidden
    Start-Sleep -Seconds 5
}

function AgentAlive {
    return ((Get-CimInstance Win32_Process -Filter "Name='python.exe'" |
        Where-Object { $_.CommandLine -match 'stardew_agent' } | Measure-Object).Count -gt 0)
}

function OllamaAlive {
    return ((Get-Process ollama -ErrorAction SilentlyContinue | Measure-Object).Count -gt 0)
}

Log '===== 守护启动 ====='
$frozenChecks = 0
$lastTime = ''
while ($true) {
    try {
        if (-not (Get-Process StardewModdingAPI -ErrorAction SilentlyContinue)) { StartGame }
        if (-not (OllamaAlive)) {
            Log 'ollama 没在跑 → 启动'
            Start-Process -FilePath 'D:\live\.tools\ollama\ollama.exe' -ArgumentList 'serve' -WindowStyle Hidden `
                -RedirectStandardOutput 'D:\live\logs\ollama.out.log' -RedirectStandardError 'D:\live\logs\ollama.err.log'
            Start-Sleep -Seconds 5
        }
        if (-not (AgentAlive)) { StartAgent }

        $gp = Get-Process StardewModdingAPI -ErrorAction SilentlyContinue
        if ($gp) { [void][SupW]::Pin([uint32]$gp[0].Id) }
        $age = ((Get-Date) - (Get-Item $state).LastWriteTime).TotalSeconds
        if ($age -gt $StaleSec) {
            $proc = Get-Process StardewModdingAPI -ErrorAction SilentlyContinue
            if ($proc) {
                $h = [SupW]::Find([uint32]$proc[0].Id)
                if ($h -ne [IntPtr]::Zero) { [SupW]::SetForegroundWindow($h) | Out-Null }
            }
            Log ("状态 {0:N0}s 未更新 → 拉窗口到前台" -f $age)
        }

        # 游戏内时间长时间不动 → 重启游戏（会自动读档）
        $t = $null
        for ($k = 0; $k -lt 3; $k++) {
            try { $d = Get-Content $state -Raw -Encoding UTF8 | ConvertFrom-Json; $t = "$($d.season)-$($d.day)-$($d.time)"; break }
            catch { Start-Sleep -Milliseconds 400 }
        }
        if (-not $t) { Start-Sleep -Seconds $CheckSec; continue }
        if ($t -eq $lastTime) { $frozenChecks++ } else { $frozenChecks = 0; $lastTime = $t }
        if ($frozenChecks -ge 10) {
            Log ("游戏内时间卡在 {0} 已 20 分钟 → 重启游戏" -f $t)
            Get-Process StardewModdingAPI -ErrorAction SilentlyContinue | Stop-Process -Force
            Start-Sleep -Seconds 8
            StartGame
            $frozenChecks = 0
        }
    } catch {
        Log ("守护异常: " + ($_.Exception.Message -split "`n")[0].Substring(0, [Math]::Min(80, ($_.Exception.Message -split "`n")[0].Length)))
    }
    Start-Sleep -Seconds $CheckSec
}
