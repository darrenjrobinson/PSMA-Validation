# PSMA Export-Runtime Timing Probe

Produces **empirical, per-cycle timing statistics** for [Granfeldt PowerShell Management Agent](https://github.com/sorengranfeldt/psma) (PSMA) export events, so you can decide — with measured numbers rather than guesswork — whether to run exports under **Windows PowerShell 5.1** (`powershell.exe`) or **PowerShell 7+** (`pwsh.exe`).

This is specifically for environments running the PSMA on the **Microsoft Entra provisioning agent's ECMA Connector Host** (the *Microsoft ECMA2Host* service), where a fresh child process is spawned for every export cycle. The ability to switch the PowerShell runtime for exports requires **Granfeldt PSMA version `6.1.0604.2026` or later** (the minimum build that exposes the `Export Use Windows PowerShell 5.1` option) — on earlier versions there is no runtime to choose between, so there is nothing for this probe to compare.

## Why this matters

The PSMA runs each operation in an **out-of-process runspace** (`RunspaceFactory.CreateOutOfProcessRunspace`) hosted in a child PowerShell process. The choice of host process — `powershell.exe` (Windows PowerShell 5.1) vs `pwsh.exe` (PowerShell 7+) — has a real, measurable cost, and the two engines win on different axes:

- **Cold start.** Windows PowerShell 5.1 starts noticeably faster than PowerShell 7. On the Microsoft Entra provisioning agent's **ECMA Connector Host** (the *Microsoft ECMA2Host* service), a **fresh child process is spawned for every export cycle**, so that cold-start cost is paid *every single cycle*. The PSMA source quotes a conservative "~1–2 seconds per cycle" — but that figure badly understates what we measured on real, locked-down production servers (see below). Under impersonation, with module loading and security tooling in the path, PowerShell 7 cold start is far heavier, and because each account is exported in its own cycle, that overhead is paid **per account**.
- **Per-object throughput.** PowerShell 7+ generally executes script faster once it is running, so for **large batch exports** its faster per-object processing can overtake the cold-start penalty.

The PSMA exposes a per-operation override exactly for this trade-off — the connectivity-parameter checkbox **`Export Use Windows PowerShell 5.1`** (`ExportUseWindowsPowerShell51`) — which forces *exports* onto Windows PowerShell 5.1 even when the connector's default engine is PowerShell 7.

Whether that checkbox helps **your** deployment depends on your host, your export script, and your typical object volumes. This probe measures the actual numbers so you can decide instead of guessing.

## What we measured in production

Five connectors on the same ECMA2Host server, profiled with this script under both runtimes. End-to-end time per account (cold start + script + API work), anonymised by API pattern:

| Connector type | API pattern | PowerShell 7 e2e/account | WinPS 5.1 e2e/account | Speedup |
|---|---|---:|---:|---:|
| A | SOAP / XML (single call) | 13.2 s | **3.8 s** | **3.5×** |
| B | REST / JSON (1–2 calls per Add) | ~14 s | 4.7 s | ~3.0× |
| C | REST / JSON (3 calls per Add) | 17.4 s | 6.1 s | 2.8× |
| D | REST + function + cache + file lookup (3–5 ops per Add) | 8.0 s | 6.0 s | 1.33× |
| E | SMB / `.proc` file write | 5.7 s | 5.6 s | 1.0× (no change, no regression) |

The pattern is consistent and explainable: **the smaller the per-account work-payload, the larger the engine-swap benefit.** Connectors with heavy per-account work (E's SMB writes, D's multi-step lookup chain) get little benefit because the *work itself* dominates and is engine-agnostic. Connectors with light per-account work (A's single SOAP call) get the largest benefit because almost all of the PowerShell 7 time was **CLR cold-start overhead, not real work** — and that overhead is eliminated on Windows PowerShell 5.1. Connector C sits between: roughly half its PS7 active-script time was real work (preserved on WinPS 5.1) and half was CLR overhead (eliminated).

The takeaway: the engine-swap saving is **not** a flat 1–2 s — it ranges from negligible to multiples of the runtime, and the only way to know where *your* connector lands is to measure it. That is what the summary below does.

## What it measures

Per probe call, written as one JSON record:

| Signal | What it tells you |
|---|---|
| **Engine** (`engine`, `psVersion`, `psEdition`) | Which runtime executed the export — `Desktop` = Windows PowerShell 5.1, `Core` = PowerShell 7+. |
| **Cold start** | Wall time from child-process spawn to the first line of your export script (CLR start + runspace open + module/script load). |
| **Cycle wall time** | In-script time from `Begin` to `End`. |
| **Per-object time** | Cycle wall time ÷ objects processed that cycle. |
| **Process reuse** | Whether a fresh host process is spawned per cycle (it is, on ECMA2Host) — which is what makes cold start a *per-cycle* cost. |

## Deploy

Copy `PSMA-Validation.ps1` to a stable path the PSMA service account can read, e.g.:

```
C:\ProgramData\PsmaValidation\PSMA-Validation.ps1
```

The Microsoft ECMA2Host service runs as **`NT AUTHORITY\NETWORK SERVICE`**, so that account needs **modify** permission on the `PsmaValidation` directory to create and append to the probe log. Grant it once:

```powershell
$dir = 'C:\ProgramData\PsmaValidation'
New-Item -ItemType Directory -Path $dir -Force | Out-Null
$acl  = Get-Acl $dir
$rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
    'NT AUTHORITY\NETWORK SERVICE','Modify','ContainerInherit,ObjectInherit','None','Allow')
$acl.AddAccessRule($rule)
Set-Acl $dir $acl
```

(If you point `PSMA_PROBE_LOG` somewhere else, grant Network Service modify rights on that directory instead.)

## Attach to an existing export.ps1

Three lines, no behavioural change to your existing logic:

```powershell
Begin {
    . 'C:\ProgramData\PsmaValidation\PSMA-Validation.ps1'
    Write-PsmaProbe -Phase Begin

    # ...your existing Begin code...
}

Process {
    Write-PsmaProbe -Phase Process -Identifier $identifier

    # ...your existing Process code...
}

End {
    Write-PsmaProbe -Phase End

    # ...your existing End code...
}
```

## Run both runtimes

To get a side-by-side comparison, run a **representative export workload under each engine in turn**:

1. Run your normal export load with the connector on one engine.
2. Toggle the **`Export Use Windows PowerShell 5.1`** checkbox in the connector's connectivity parameters.
3. Run the same load again.

> **Wait for the post-change import.** Changing the engine on a connector triggers an **import** on that connector. Let that import run to completion **before** adding accounts to be synchronised to the application — otherwise the export timings you capture won't reflect a steady state under the new runtime.

Both runs append to the same log; the summary groups them by engine automatically. Aim for several real export cycles per engine (15–60 minutes of normal operation) so the averages are stable.

## Observe

```powershell
. 'C:\ProgramData\PsmaValidation\PSMA-Validation.ps1'
Get-PsmaProbeSummary
```

The summary prints, grouped by engine: cold start, cycle wall time, and per-object time (min / avg / median / max), then a **side-by-side comparison** and a **recommendation** for export workloads. Example:

```
=== Comparison (averages per export cycle) ===
  cold start             WinPS5.1   0.650s   PS7+   2.200s   delta   1.550s [WinPS 5.1 faster]
  in-script wall time    WinPS5.1   0.463s   PS7+   0.255s   delta   0.208s [PS 7+ faster]
  per object             WinPS5.1    92.5ms   PS7+    51.0ms   delta    41.5ms [PS 7+ faster]
  TOTAL per cycle        WinPS5.1   1.112s   PS7+   2.455s   delta   1.342s [WinPS 5.1 faster]
  (TOTAL includes cold start because a fresh process is spawned per cycle.)

=== Recommendation for export events ===
  Windows PowerShell 5.1 is ~1.34s/cycle faster overall.
  Enable the connector option "Export Use Windows PowerShell 5.1".
  Cold start drives it: 0.65s (5.1) vs 2.20s (7+) paid every cycle.
```

## Interpret

The recommendation is driven by **TOTAL per cycle**, computed correctly for your deployment shape:

- **Fresh process per cycle** (ECMA2Host): `TOTAL = cold start + in-script wall time`. Cold start is paid every cycle and usually dominates for high-frequency, low-volume exports → **enable** `Export Use Windows PowerShell 5.1`.
- **Reused process** (e.g. a FIM/MIM run step where the engine starts once per run): `TOTAL = in-script wall time` only. Cold start amortises away, so **per-object** time dominates and PowerShell 7+ often wins on large batches.

The `Process reuse` section tells you which shape you measured. If only one engine has been observed, the summary prompts you to run the other so it can produce the comparison.

> **Large batches:** if PowerShell 7+ shows a lower *per-object* time but a higher *TOTAL*, your current cycles are small enough that cold start dominates. Re-check the TOTAL against your real per-cycle object counts — at high enough volumes, PS 7+'s faster processing can overtake the cold-start penalty.

## Output format

JSON Lines at `%ProgramData%\PsmaValidation\probe.jsonl` (or `$env:PSMA_PROBE_LOG` if set). One record per phase invocation. Cross-process-safe via named mutex `Global\PsmaProbeLog`.

```json
{"ts":"2026-05-30T...","phase":"Begin","engine":"Windows PowerShell 5.1.26100","psVersion":"5.1.26100","psEdition":"Desktop","is64BitProcess":true,"pid":12345,"processStartTimeUtc":"2026-05-30T...","processInstance":"...","cycleId":"...","cycleCount":3,"appDomainAgeSec":0.04}
```

`processInstance` is a GUID minted once per host process; comparing it across cycles is how the probe detects whether a fresh process was spawned per cycle.

## Safety

- Append-only. Never reads or modifies existing files outside its own log.
- Adds ~5–20 ms per invocation.
- Failure modes are silenced — if logging or type registration fails, the export continues unaffected.
- Remove the three `Write-PsmaProbe` lines from `export.ps1` when finished. No other cleanup needed.
