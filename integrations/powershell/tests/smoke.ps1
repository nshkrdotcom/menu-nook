$ErrorActionPreference = 'Stop'
Import-Module (Join-Path (Split-Path $PSScriptRoot) 'Jarvis.Recorder.psm1') -Force
$seen = [Collections.Generic.List[object]]::new()
Start-JarvisShellObservation -Session ('a'*32) -Workspace ('b'*32) -Sink { param($e) $seen.Add($e) }
Invoke-JarvisObserved -Tool git -ArgumentList @('--version') | Out-Null
if ($LASTEXITCODE -ne 0 -or $seen.Count -ne 2 -or $seen[0].run -ne $seen[1].run) { throw 'Run boundary contract failed' }
if (($seen | ConvertTo-Json -Depth 4) -match '--version') { throw 'Arguments leaked' }
Stop-JarvisShellObservation
