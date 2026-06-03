<#
.SYNOPSIS
    Granfeldt PSMA Export-Runtime Timing Probe -- Windows PowerShell 5.1 vs PowerShell 7+

.DESCRIPTION
    Produces empirical, per-cycle timing statistics for Granfeldt PowerShell Management
    Agent (PSMA) export events, so you can decide -- with measured numbers rather than
    guesswork -- whether to run exports under Windows PowerShell 5.1 (powershell.exe) or
    PowerShell 7+ (pwsh.exe).

    Background:
        The PSMA spins up an out-of-process runspace (CreateOutOfProcessRunspace) in a
        child PowerShell host for each operation. On the Microsoft Entra provisioning
        agent's ECMA Connector Host (Microsoft ECMA2Host service) a fresh child process
        is spawned for EVERY export cycle, so that host pays full PowerShell cold start
        every cycle. Windows PowerShell 5.1 starts noticeably faster than pwsh 7 in this
        scenario, which is why the connector exposes the per-operation override
        "Export Use Windows PowerShell 5.1" (config parameter ExportUseWindowsPowerShell51).

        This probe lets you quantify that trade-off on YOUR host, with YOUR export script
        and YOUR object volumes, instead of relying on the source code's "~1-2s/cycle"
        rule of thumb.

    What each probe call captures:
        * The engine actually executing the export  -- PSVersion, PSEdition (Desktop =
          Windows PowerShell 5.1, Core = PowerShell 7+), 32/64-bit.
        * Cold-start cost  -- wall time from child-process spawn to the first line of the
          export script running (CLR start + runspace open + module/script load).
        * Per-cycle wall time and per-object processing time (Begin -> Process* -> End).
        * Whether the child process is reused across cycles (it is not, on ECMA2Host),
          which is what makes cold start a per-cycle cost rather than a one-off.

.USAGE
    Drop-in attachment to an existing export.ps1 (add three lines, no other changes):

        Begin {
            . 'C:\ProgramData\PsmaValidation\PSMA-Validation.ps1'
            Write-PsmaProbe -Phase Begin
            ...your existing Begin code...
        }
        Process {
            Write-PsmaProbe -Phase Process -Identifier $identifier
            ...your existing Process code...
        }
        End {
            Write-PsmaProbe -Phase End
            ...your existing End code...
        }

    To compare the two runtimes, run a representative export workload under each engine in
    turn (toggle the connector's "Export Use Windows PowerShell 5.1" checkbox between runs)
    and let the probe log accumulate. The summary groups results by engine automatically.

.ANALYSIS
    After running representative export workloads under each runtime, analyse with:

        . '.\PSMA-Validation.ps1'
        Get-PsmaProbeSummary

    Reports, grouped by engine: cold-start cost, per-cycle wall time, and per-object
    processing time -- followed by a side-by-side comparison and a recommendation for
    export workloads.

.LOG FORMAT
    JSON Lines, one record per phase invocation, written to:
        $env:PSMA_PROBE_LOG  (if set)
      or
        $env:ProgramData\PsmaValidation\probe.jsonl  (default)

    Cross-process safe via named mutex (Global\PsmaProbeLog).
#>

# ----- Log path resolution -----
$Script:PsmaProbeLogPath = if ($env:PSMA_PROBE_LOG) {
    $env:PSMA_PROBE_LOG
} else {
    Join-Path $env:ProgramData 'PsmaValidation\probe.jsonl'
}

$Script:PsmaProbeLogDir = Split-Path $Script:PsmaProbeLogPath -Parent
if (-not (Test-Path $Script:PsmaProbeLogDir)) {
    New-Item -Path $Script:PsmaProbeLogDir -ItemType Directory -Force | Out-Null
}

# ----- Per-process probe type (registered ONCE per host process) -----
# Registered once per child PowerShell process (powershell.exe / pwsh.exe). It mints a
# per-process GUID and tracks cycle/invocation counters, so the summary can tell whether a
# process was reused across cycles (it is not, on ECMA2Host) and therefore whether cold
# start is a per-cycle cost.
# If the type already exists from a prior invocation in the same process, skip
# re-registration.
if (-not ('PsmaProbe' -as [type])) {
    # The Add-Type call is wrapped in try/catch because its compile failures are
    # *terminating* errors that -ErrorAction SilentlyContinue does NOT actually suppress
    # (observed escaping as a RemoteException through PSRP). Without the catch, a
    # compile failure here would take the host script (export.ps1) down with it.
    # Write-PsmaProbe below has its own type-existence guard, so if registration fails
    # the probe just becomes a no-op for that process. The embedded C# uses only
    # mscorlib/System types, so it compiles identically under WinPS 5.1 and PS7+ with no
    # -ReferencedAssemblies needed.
    $psmaProbeCsCode = @'
using System;
using System.Threading;

public static class PsmaProbe
{
    private static int _cycleCount = 0;
    private static int _processInvocationCount = 0;
    private static readonly DateTime _firstSeen = DateTime.UtcNow;

    // ProcessInstance is generated when the static ctor runs, i.e. once per process.
    // If two probe entries share the same ProcessInstance GUID, they ran in the same
    // host process; different GUIDs == different process == a fresh cold start.
    public static readonly Guid ProcessInstance = Guid.NewGuid();

    public static int IncrementCycle() { return Interlocked.Increment(ref _cycleCount); }
    public static int IncrementInvocation() { return Interlocked.Increment(ref _processInvocationCount); }

    public static int CycleCount { get { return _cycleCount; } }
    public static double SecondsAlive { get { return (DateTime.UtcNow - _firstSeen).TotalSeconds; } }
}
'@

    try {
        Add-Type -TypeDefinition $psmaProbeCsCode -ErrorAction SilentlyContinue
    } catch { <# diagnostic-only - never crash host #> }
}

# Per-cycle correlation id. Reset on Begin, carried through Process and End.
$Script:PsmaProbeCycleId = $null

function Write-PsmaProbe {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)]
        [ValidateSet('Begin','Process','End')]
        [string] $Phase,

        [string] $Identifier = ''
    )

    # Defence-in-depth: if the Add-Type at the top of this script silently failed
    # (e.g. on a runtime that won't compile the embedded C# for any reason), become
    # a no-op rather than throwing and taking the host export/import script down
    # with us. The probe is a diagnostic; it must never break the script it lives in.
    if (-not ('PsmaProbe' -as [type])) { return }

    $now = [DateTime]::UtcNow
    $invocationNum = [PsmaProbe]::IncrementInvocation()
    $cycleNum = $null

    if ($Phase -eq 'Begin') {
        $Script:PsmaProbeCycleId = [Guid]::NewGuid().ToString()
        $cycleNum = [PsmaProbe]::IncrementCycle()
    } else {
        $cycleNum = [PsmaProbe]::CycleCount
    }

    # Capture process start time defensively -- Get-Process may be denied under
    # PSMA impersonation. Failure is non-fatal.
    $procStart = $null
    try {
        $procStart = ((Get-Process -Id $PID -ErrorAction Stop).StartTime).ToUniversalTime().ToString('o')
    } catch { }

    # Engine identity -- this is what lets the summary compare WinPS 5.1 vs PS7+.
    # PSEdition 'Desktop' == Windows PowerShell 5.1 (powershell.exe);
    # PSEdition 'Core'    == PowerShell 6/7+ (pwsh.exe).
    $probeEdition = if ($PSVersionTable.PSEdition) { $PSVersionTable.PSEdition } else { 'Desktop' }
    $engineLabel = if ($probeEdition -eq 'Core') {
        'PowerShell ' + $PSVersionTable.PSVersion.ToString()
    } else {
        'Windows PowerShell ' + $PSVersionTable.PSVersion.ToString()
    }

    $entry = [ordered]@{
        ts                   = $now.ToString('o')
        phase                = $Phase
        engine               = $engineLabel
        psVersion            = $PSVersionTable.PSVersion.ToString()
        psEdition            = $probeEdition
        is64BitProcess       = [Environment]::Is64BitProcess
        pid                  = $PID
        processStartTimeUtc  = $procStart
        processInstance      = [PsmaProbe]::ProcessInstance.ToString()
        cycleId              = $Script:PsmaProbeCycleId
        cycleCount           = $cycleNum
        invocationNum        = $invocationNum
        appDomainAgeSec      = [Math]::Round([PsmaProbe]::SecondsAlive, 3)
        identifier           = $Identifier
    }

    $line = ($entry | ConvertTo-Json -Compress -Depth 5)

    # Cross-process-safe append. The named mutex coordinates writes if multiple
    # pwsh.exe processes run concurrently (e.g. overlapping export cycles).
    $mutex = $null
    try {
        $mutex = New-Object System.Threading.Mutex($false, 'Global\PsmaProbeLog')
        $null = $mutex.WaitOne(5000)
        Add-Content -Path $Script:PsmaProbeLogPath -Value $line -ErrorAction SilentlyContinue
    } catch {
        # Last-resort: write without mutex if mutex creation failed
        try { Add-Content -Path $Script:PsmaProbeLogPath -Value $line -ErrorAction SilentlyContinue } catch { }
    } finally {
        if ($mutex) {
            try { $mutex.ReleaseMutex() } catch { }
            try { $mutex.Dispose() } catch { }
        }
    }
}

function Get-PsmaProbeSummary {
    [CmdletBinding()]
    param(
        [string] $LogPath = $Script:PsmaProbeLogPath,

        # Discard records older than this -- useful when the file accumulates over weeks.
        [int] $LastMinutes = 0
    )

    if (-not (Test-Path $LogPath)) {
        Write-Warning "Log file not found: $LogPath"
        return
    }

    # Robust ts -> DateTime: ConvertFrom-Json may have already coerced an ISO string to a
    # [DateTime], in which case re-parsing it via culture-sensitive Parse fails on en-AU
    # (slash dates). Treat already-DateTime values as-is; only Parse strings, and parse
    # them with RoundtripKind under InvariantCulture so the "o" format always works.
    $toDT = {
        param($v)
        if ($null -eq $v) { return $null }
        if ($v -is [DateTime]) { return $v.ToUniversalTime() }
        return [DateTime]::Parse([string]$v, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
    }

    $entries = Get-Content $LogPath -ErrorAction Stop | ForEach-Object {
        try { $_ | ConvertFrom-Json } catch { }
    } | Where-Object { $_ }

    if ($LastMinutes -gt 0) {
        $cutoff = [DateTime]::UtcNow.AddMinutes(-$LastMinutes)
        $entries = $entries | Where-Object { (& $toDT $_.ts) -ge $cutoff }
    }

    if (-not $entries) {
        Write-Warning "No probe entries found in $LogPath"
        return
    }

    $first = & $toDT ($entries | Select-Object -First 1).ts
    $last  = & $toDT ($entries | Select-Object -Last 1).ts
    $spanMin = [Math]::Round(($last - $first).TotalMinutes, 1)

    # Wrap in @() -- when Group-Object produces a single group, PowerShell collapses the
    # result and .Count then reports the group's item count instead of the number of groups.
    $byEngine = @($entries | Group-Object engine | Sort-Object Name)
    $allCycles = @($entries | Where-Object { $_.phase -eq 'Begin' })

    Write-Host ''
    Write-Host '=== PSMA Export-Runtime Timing Summary ===' -ForegroundColor Cyan
    Write-Host ('  Log file:              {0}' -f $LogPath)
    Write-Host ('  Window:                {0:o}  ->  {1:o}  ({2} min)' -f $first, $last, $spanMin)
    Write-Host ('  Total log entries:     {0}' -f $entries.Count)
    Write-Host ('  Cycles (Begin count):  {0}' -f $allCycles.Count)
    Write-Host ('  Engines observed:      {0}  ({1})' -f $byEngine.Count, (($byEngine | ForEach-Object { $_.Name }) -join ', '))
    Write-Host ''

    if ($allCycles.Count -lt 1) {
        Write-Host '  No complete cycles observed -- collect more data before drawing conclusions.' -ForegroundColor DarkGray
        return
    }

    # ----- Helper: compute timing stats for a set of entries belonging to ONE engine -----
    # Returns a PSCustomObject of per-engine aggregates, or $null if no usable cycle data.
    $computeEngineStats = {
        param($engineEntries)

        $begins = @($engineEntries | Where-Object { $_.phase -eq 'Begin' } | Sort-Object ts)
        $ends   = @($engineEntries | Where-Object { $_.phase -eq 'End'   } | Sort-Object ts)
        if ($begins.Count -lt 1) { return $null }

        $coldStarts = New-Object System.Collections.Generic.List[double]
        $cycleWall  = New-Object System.Collections.Generic.List[double]
        $perObject  = New-Object System.Collections.Generic.List[double]
        $objCounts  = New-Object System.Collections.Generic.List[int]

        foreach ($b in $begins) {
            $beginT = & $toDT $b.ts

            # Cold start: child-process spawn -> first line of the export script.
            if ($b.processStartTimeUtc) {
                $procT = & $toDT $b.processStartTimeUtc
                $cs = ($beginT - $procT).TotalSeconds
                if ($cs -ge 0 -and $cs -lt 600) { $coldStarts.Add($cs) }
            }

            # Match this cycle's End by cycleId (preferred) or first End after this Begin.
            $cycleEnd = $null
            if ($b.cycleId) {
                $cycleEnd = $ends | Where-Object { $_.cycleId -eq $b.cycleId } | Select-Object -First 1
            }
            if (-not $cycleEnd) {
                $cycleEnd = $ends | Where-Object { (& $toDT $_.ts) -ge $beginT } | Select-Object -First 1
            }

            # Objects processed this cycle.
            $procPhases = if ($b.cycleId) {
                @($engineEntries | Where-Object { $_.phase -eq 'Process' -and $_.cycleId -eq $b.cycleId })
            } else { @() }
            $objCounts.Add($procPhases.Count)

            if ($cycleEnd) {
                $wall = ((& $toDT $cycleEnd.ts) - $beginT).TotalSeconds
                if ($wall -ge 0) {
                    $cycleWall.Add($wall)
                    if ($procPhases.Count -gt 0) {
                        $perObject.Add(($wall * 1000.0) / $procPhases.Count)  # ms/object
                    }
                }
            }
        }

        $stat = {
            param($list)
            if ($list.Count -eq 0) { return $null }
            $sorted = @($list | Sort-Object)
            $mid = [int][Math]::Floor($sorted.Count / 2)
            $median = if ($sorted.Count % 2 -eq 1) { $sorted[$mid] } else { ($sorted[$mid - 1] + $sorted[$mid]) / 2 }
            [PSCustomObject]@{
                Count  = $sorted.Count
                Min    = $sorted[0]
                Avg    = ($list | Measure-Object -Average).Average
                Median = $median
                Max    = $sorted[$sorted.Count - 1]
            }
        }

        [PSCustomObject]@{
            Cycles       = $begins.Count
            TotalObjects = ($objCounts | Measure-Object -Sum).Sum
            ColdStart    = & $stat $coldStarts   # seconds
            CycleWall    = & $stat $cycleWall    # seconds
            PerObject    = & $stat $perObject    # ms/object
        }
    }

    $fmtSec = { param($s) if ($null -eq $s) { 'n/a' } else { '{0,7:N3}s' -f $s } }
    $fmtMs  = { param($s) if ($null -eq $s) { 'n/a' } else { '{0,7:N1}ms' -f $s } }

    # ----- Per-engine breakdown -----
    $engineResults = @{}
    foreach ($eg in $byEngine) {
        $s = & $computeEngineStats $eg.Group
        $engineResults[$eg.Name] = $s

        Write-Host ('=== {0} ===' -f $eg.Name) -ForegroundColor Cyan
        if ($null -eq $s) {
            Write-Host '  No complete cycle observed for this engine yet.' -ForegroundColor DarkGray
            Write-Host ''
            continue
        }
        Write-Host ('  Cycles measured:       {0}' -f $s.Cycles)
        Write-Host ('  Objects processed:     {0}' -f $s.TotalObjects)
        Write-Host '             metric          min        avg     median        max     n'
        $row = {
            param($label, $st, $fmt)
            if ($null -eq $st) {
                Write-Host ('  {0,-18} {1}' -f $label, '(no data)')
            } else {
                Write-Host ('  {0,-18} {1} {2} {3} {4}  {5,3}' -f $label,
                    (& $fmt $st.Min), (& $fmt $st.Avg), (& $fmt $st.Median), (& $fmt $st.Max), $st.Count)
            }
        }
        & $row 'cold start'      $s.ColdStart $fmtSec
        & $row 'cycle wall time' $s.CycleWall $fmtSec
        & $row 'per object'      $s.PerObject $fmtMs
        Write-Host ''
    }

    # ----- Side-by-side comparison + recommendation -----
    $winps = $engineResults.Keys | Where-Object { $_ -like 'Windows PowerShell*' } | Select-Object -First 1
    $ps7   = $engineResults.Keys | Where-Object { $_ -like 'PowerShell *' }        | Select-Object -First 1

    if ($winps -and $ps7 -and $engineResults[$winps] -and $engineResults[$ps7]) {
        $a = $engineResults[$winps]   # Windows PowerShell 5.1
        $b = $engineResults[$ps7]     # PowerShell 7+

        # Is a fresh host process spawned per cycle for this engine? (true on ECMA2Host).
        # If so, cold start is paid EVERY cycle and belongs in the per-cycle total. If the
        # process is reused (e.g. a FIM/MIM run step), cold start is a one-off and is
        # excluded from the per-cycle total.
        $isFreshPerCycle = {
            param($egName)
            $g = ($byEngine | Where-Object { $_.Name -eq $egName }).Group
            $procs = @($g | Group-Object processInstance).Count
            $cyc   = @($g | Where-Object { $_.phase -eq 'Begin' }).Count
            return ($cyc -ge 1 -and $procs -ge $cyc)
        }
        $aFresh = & $isFreshPerCycle $winps
        $bFresh = & $isFreshPerCycle $ps7

        # Effective per-cycle total = (cold start if paid per cycle) + in-script wall time.
        $totalAvg = {
            param($stat, $fresh)
            if ($null -eq $stat.CycleWall) { return $null }
            $cold = if ($fresh -and $stat.ColdStart) { $stat.ColdStart.Avg } else { 0 }
            return $cold + $stat.CycleWall.Avg
        }
        $aTotal = & $totalAvg $a $aFresh
        $bTotal = & $totalAvg $b $bFresh

        Write-Host '=== Comparison (averages per export cycle) ===' -ForegroundColor Cyan

        $cmp = {
            param($label, $aVal, $bVal, $fmt)
            if ($null -eq $aVal -or $null -eq $bVal) {
                Write-Host ('  {0,-22} insufficient data' -f $label); return
            }
            $delta = $bVal - $aVal   # PS7 minus WinPS5.1; positive => WinPS5.1 faster
            $faster = if ([Math]::Abs($delta) -lt 1e-9) { 'tie' }
                      elseif ($delta -gt 0) { 'WinPS 5.1 faster' }
                      else { 'PS 7+ faster' }
            Write-Host ('  {0,-22} WinPS5.1 {1}   PS7+ {2}   delta {3} [{4}]' -f $label,
                (& $fmt $aVal), (& $fmt $bVal), (& $fmt ([Math]::Abs($delta))), $faster)
        }
        & $cmp 'cold start'  ($a.ColdStart.Avg) ($b.ColdStart.Avg) $fmtSec
        & $cmp 'in-script wall time' ($a.CycleWall.Avg) ($b.CycleWall.Avg) $fmtSec
        & $cmp 'per object'   ($a.PerObject.Avg) ($b.PerObject.Avg) $fmtMs
        & $cmp 'TOTAL per cycle' $aTotal $bTotal $fmtSec
        if ($aFresh -or $bFresh) {
            Write-Host '  (TOTAL includes cold start because a fresh process is spawned per cycle.)' -ForegroundColor DarkGray
        } else {
            Write-Host '  (TOTAL excludes cold start because the host process is reused across cycles.)' -ForegroundColor DarkGray
        }
        Write-Host ''

        Write-Host '=== Recommendation for export events ===' -ForegroundColor Cyan
        if ($null -ne $aTotal -and $null -ne $bTotal) {
            $delta = $bTotal - $aTotal   # positive => WinPS 5.1 faster overall
            if ($delta -gt 0.1) {
                Write-Host ('  Windows PowerShell 5.1 is ~{0:N2}s/cycle faster overall.' -f $delta) -ForegroundColor Green
                Write-Host '  Enable the connector option "Export Use Windows PowerShell 5.1".'
                if ($aFresh -and $a.ColdStart -and $b.ColdStart) {
                    Write-Host ('  Cold start drives it: {0:N2}s (5.1) vs {1:N2}s (7+) paid every cycle.' -f $a.ColdStart.Avg, $b.ColdStart.Avg)
                }
                if ($a.PerObject -and $b.PerObject -and ($b.PerObject.Avg -lt $a.PerObject.Avg)) {
                    Write-Host '  NOTE: PS 7+ has lower per-object time. For LARGE batch exports its faster'
                    Write-Host '  per-object processing can overtake the cold-start penalty -- re-check the'
                    Write-Host '  TOTAL against your real per-cycle object counts before committing.'
                }
            }
            elseif ($delta -lt -0.1) {
                Write-Host ('  PowerShell 7+ is ~{0:N2}s/cycle faster overall.' -f ([Math]::Abs($delta))) -ForegroundColor Green
                Write-Host '  Leave exports on PowerShell 7+ (do not enable the WinPS 5.1 override).'
                if ($a.PerObject -and $b.PerObject -and ($b.PerObject.Avg -lt $a.PerObject.Avg)) {
                    Write-Host '  PS 7+''s faster per-object processing outweighs its slower cold start at'
                    Write-Host '  your export volumes.'
                }
            }
            else {
                Write-Host '  Engines are within ~0.1s/cycle of each other -- the runtime choice is not'
                Write-Host '  performance-driven here. Pick based on script compatibility / module needs.' -ForegroundColor Yellow
            }
        }
    }
    elseif ($winps -xor $ps7) {
        Write-Host '=== Comparison ===' -ForegroundColor Cyan
        Write-Host '  Only one runtime observed so far. Run the same export workload under the other'
        Write-Host '  engine (toggle "Export Use Windows PowerShell 5.1") to get a side-by-side result.' -ForegroundColor Yellow
        Write-Host ''
    }

    # ----- Process-reuse note (why cold start is a per-cycle cost) -----
    $byProcessInstance = @($entries | Group-Object processInstance)
    Write-Host ''
    Write-Host '=== Process reuse ===' -ForegroundColor Cyan
    Write-Host ('  {0} cycle(s) ran across {1} distinct host process(es).' -f $allCycles.Count, $byProcessInstance.Count)
    if ($byProcessInstance.Count -ge $allCycles.Count -and $allCycles.Count -ge 2) {
        Write-Host '  A fresh process per cycle (expected on ECMA2Host) -- cold start is paid EVERY'
        Write-Host '  cycle, so it weighs heavily in the runtime decision above.'
    } elseif ($byProcessInstance.Count -eq 1 -and $allCycles.Count -ge 2) {
        Write-Host '  One process served all cycles (e.g. FIM/MIM run step) -- cold start is paid once,'
        Write-Host '  so per-object time matters far more than cold start for the runtime decision.'
    }

    # ----- Per-cycle detail -----
    Write-Host ''
    Write-Host '=== Per-cycle detail ===' -ForegroundColor Cyan
    $allCycles | Sort-Object ts | ForEach-Object {
        ('  {0}  {1,-26}  pid={2,-6}  cycle#={3,-4}' -f $_.ts, $_.engine, $_.pid, $_.cycleCount)
    }
}
