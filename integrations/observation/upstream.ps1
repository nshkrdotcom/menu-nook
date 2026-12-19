# Pinned upstream packages already qualified in the previous workstation session.
# No package manager, global PATH modification or user configuration changes.
$NookUpstream = @{
    'otel-windows' = @('open-telemetry/opentelemetry-collector-releases','v0.167.0','otelcol-contrib_0.167.0_windows_amd64.tar.gz','ef35fd842f49c3627c3b252a4ff59842114753160fd97fdac877b3dc218dd51a')
    'watchexec-windows' = @('watchexec/watchexec','v2.8.0','watchexec-2.8.0-x86_64-pc-windows-msvc.zip','0c872fc18c8e801f21614c6daf2504a5826d5c705bb67f7a583d879f5410d9ea')
    'watchexec-linux' = @('watchexec/watchexec','v2.8.0','watchexec-2.8.0-x86_64-unknown-linux-gnu.tar.xz','21839e9840ef592b4d571885ccbd692f54ae5bd4231f3caf29fcf31fa7723afe')
    'tetragon-linux' = @('cilium/tetragon','v1.8.0','tetragon-v1.8.0-amd64.tar.gz','e88691c5f05a2a61aba58974a080603050b924c7f13ecc06f3d05172feb05f59')
}
function Get-NookUpstreamAsset([string]$Name,[string]$Cache) {
    $asset = $NookUpstream[$Name]
    if (!$asset) { throw 'Unknown pinned upstream package.' }
    [void](New-Item -ItemType Directory -Path $Cache -Force)
    $path = Join-Path $Cache $asset[2]
    if (!(Test-Path -LiteralPath $path -PathType Leaf)) {
        $pending = "$path.$([guid]::NewGuid().ToString('N')).download"
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            $previousProgress = $ProgressPreference
            try {
                $ProgressPreference = 'SilentlyContinue'
                Invoke-WebRequest -UseBasicParsing -Uri ("https://github.com/{0}/releases/download/{1}/{2}" -f $asset[0],$asset[1],$asset[2]) -OutFile $pending
            } finally { $ProgressPreference = $previousProgress }
            if ((Get-FileHash -LiteralPath $pending -Algorithm SHA256).Hash -ine $asset[3]) { throw "Pinned package digest mismatch: $Name" }
            [IO.File]::Move($pending,$path)
        } finally { if (Test-Path -LiteralPath $pending) { Remove-Item -LiteralPath $pending -Force } }
    }
    $item = Get-Item -LiteralPath $path -Force
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $item.Length -gt 512MB -or (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ine $asset[3]) { throw "Pinned cache mismatch: $Name" }
    return $path
}
function Copy-NookUpstreamExecutable([string]$Name,[string]$Cache,[string]$Destination,[string]$Executable) {
    $asset = Get-NookUpstreamAsset $Name $Cache
    $stage = Join-Path (Split-Path $Destination -Parent) ('upstream-' + [guid]::NewGuid().ToString('N'))
    [void](New-Item -ItemType Directory -Path $stage)
    try {
        $copy = Join-Path $stage ([IO.Path]::GetFileName($asset))
        Copy-Item -LiteralPath $asset -Destination $copy
        if ((Get-FileHash -LiteralPath $copy -Algorithm SHA256).Hash -ine $NookUpstream[$Name][3]) { throw 'Private package copy mismatch.' }
        $extract = Join-Path $stage 'package'
        [void](New-Item -ItemType Directory -Path $extract)
        & "$env:SystemRoot\System32\tar.exe" -xf $copy -C $extract
        if ($LASTEXITCODE -ne 0) { throw 'Pinned package extraction failed.' }
        $files = @(Get-ChildItem -LiteralPath $extract -Filter $Executable -File -Recurse)
        if ($files.Count -ne 1 -or ($files[0].Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Unexpected upstream executable layout.' }
        Copy-Item -LiteralPath $files[0].FullName -Destination $Destination
    } finally { Remove-Item -LiteralPath $stage -Recurse -Force }
}
function New-NookWindowsReceiver([string]$Channel,[int[]]$Events,[string]$Field,[string]$Value,[string]$Cutoff) {
    if ($Value -match "['<>\x00-\x1f]" -or $Cutoff -cnotmatch '^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$') { throw 'Invalid Windows receiver selection.' }
    $kinds = ($Events | ForEach-Object { 'EventID=' + $_ }) -join ' or '
    $xpath = "*[System[($kinds) and TimeCreated[@SystemTime >= '$Cutoff']]] and *[EventData[Data[@Name='$Field']='$Value']]"
    $query = '<QueryList><Query Id="0" Path="' + $Channel + '"><Select Path="' + $Channel + '">' + [Security.SecurityElement]::Escape($xpath) + '</Select></Query></QueryList>'
    @{query=$query;start_at='beginning';poll_interval='250ms';storage='file_storage';suppress_rendering_info=$true;raw=$true;max_reads=32;retry_on_failure=@{enabled=$true;max_elapsed_time='0s'}}
}
function Write-NookCollectorConfig($Plan,[string]$OutputFile) {
    $win = @($Plan.sources | Where-Object {$_.kind -ceq 'windows-processes'})
    $linux = @($Plan.sources | Where-Object {$_.kind -ceq 'ubuntu-processes'})
    if ($win.Count -ne 1 -or $linux.Count -lt 1 -or $linux.Count -gt 8) { throw 'Invalid native process selection.' }
    $roots = @()
    foreach ($source in $linux) {
        $root = $source.target.root
        $uid = $source.target.uid
        if (($uid -isnot [int] -and $uid -isnot [long]) -or $uid -lt 1 -or $uid -gt 4294967295) { throw 'Invalid WSL uid.' }
        if ($root -cnotmatch '^/home/(?:[A-Za-z0-9_.-]+/)*[A-Za-z0-9_.-]+$' -or @($root.Split('/') | Where-Object {$_ -in @('.','..')}).Count) { throw 'Invalid WSL root.' }
        foreach ($prior in $roots) { if ($root -ceq $prior -or $root.StartsWith($prior+'/') -or $prior.StartsWith($root+'/')) { throw 'Overlapping WSL roots.' } }
        $roots += $root
    }
    $w = $win[0].target
    $receivers = @{
        'windows_event_log/sysmon' = (New-NookWindowsReceiver 'Microsoft-Windows-Sysmon/Operational' @(1,5) 'User' $w.account $Plan.cutoff)
        'windows_event_log/exit' = (New-NookWindowsReceiver 'Security' @(4689) 'SubjectUserSid' $w.sid $Plan.cutoff)
        'filelog/tetragon' = @{
            include=@(([string]$Plan.spool).Replace('\','/') + '/events*.jsonl');start_at='beginning';storage='file_storage';include_file_path=$false;include_file_name=$false;poll_interval='250ms';max_log_size='16KiB';max_log_size_behavior='truncate';retry_on_failure=@{enabled=$true;max_elapsed_time='0s'}
            operators=@(
                @{type='add';field='resource["jarvis.distribution"]';value=$linux[0].target.distribution},
                @{type='json_parser';on_error='send_quiet';parse_to='body';parse_ints=$true}
            )
        }
    }
    $argPattern = '(?s)<Data\s+Name=[''\"](?:CommandLine|ParentCommandLine)[''\"]>[^<]*</Data>'
    $encoded = ConvertTo-Json -InputObject $argPattern -Compress
    $processors = @{'transform/windows_arguments'=@{error_mode='propagate';log_statements=@('replace_pattern(log.body, ' + $encoded + ', "")')}}
    # The shared export contains only selected process exec/exit records. An
    # unparseable or unscopable record is uncertainty for every enrolled WSL
    # process scope. Discard its contents before it reaches any persistent
    # exporter queue; the existing host decoder turns the marker into a gap.
    # These type guards are also used before indexing a parsed body in filters.
    # Validate only the attribution needed to make a safe upstream exclusion.
    # BEAM independently validates native identity, namespace and evidence.
    $absolutePattern=ConvertTo-Json -InputObject '^/([^/]+(/[^/]+)*)?$' -Compress
    $badPathPattern=ConvertTo-Json -InputObject '(^|/)\.{1,2}(/|$)|[\x00-\x1f\x7f]' -Compress
    $nodePattern=ConvertTo-Json -InputObject '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}_[1-9][0-9]{0,9}_[1-9][0-9]{0,9}$' -Compress
    $shape=@(foreach ($event in @('process_exec','process_exit')) {
        $bodyPath='log.body["'+$event+'"]'
        $other=if ($event -ceq 'process_exec') {'process_exit'} else {'process_exec'}
        $processPath=$bodyPath+'["process"]'
        $cwdPath=$processPath+'["cwd"]'
        $uidPath=$processPath+'["uid"]'
        $pidPath=$processPath+'["pid"]'
        $nsPath=$processPath+'["ns"]'
        $pidNsPath=$nsPath+'["pid"]["inum"]'
        $mntNsPath=$nsPath+'["mnt"]["inum"]'
        $nodePath='log.body["node_name"]'
        '('+(@(
            'IsMap(log.body)', ('IsMap('+$bodyPath+')'), ('log.body["'+$other+'"] == nil'), ('IsMap('+$processPath+')'),
            ('IsString('+$cwdPath+')'), ('Len('+$cwdPath+') <= 1024'), ('IsMatch('+$cwdPath+', '+$absolutePattern+')'), ('not IsMatch('+$cwdPath+', '+$badPathPattern+')'),
            ('IsInt('+$uidPath+')'), ($uidPath+' >= 0'), ($uidPath+' <= 4294967295'),
            ('IsInt('+$pidPath+')'), ($pidPath+' > 0'), ($pidPath+' <= 4294967295'),
            ('IsMap('+$nsPath+')'), ('IsMap('+$nsPath+'["pid"])'), ('IsMap('+$nsPath+'["mnt"])'),
            ('IsInt('+$pidNsPath+')'), ($pidNsPath+' > 0'), ($pidNsPath+' <= 4294967295'),
            ('IsInt('+$mntNsPath+')'), ($mntNsPath+' > 0'), ($mntNsPath+' <= 4294967295'),
            ('IsString('+$nodePath+')'), ('IsMatch('+$nodePath+', '+$nodePattern+')'),
            ($nodePath+' == Concat([Substring('+$nodePath+', 0, 36), String('+$pidNsPath+'), String('+$mntNsPath+')], "_")')
        ) -join ' and ')+')'
    })
    $processors['transform/tetragon_incomplete']=@{
        error_mode='propagate'
        log_statements=@('set(log.body, "jarvis:incomplete") where not ('+($shape -join ' or ')+')')
    }
    $exports=@{}; $pipelines=@{}
    foreach ($source in (@($win) + @($linux))) {
        $id = [string]$source.id
        if ($id -cnotmatch '^[a-f0-9]{32}$') { throw 'Invalid source ID.' }
        $key = if ($Plan.keys -is [hashtable]) { $Plan.keys[$id] } else { $Plan.keys.$id }
        if ($key -cnotmatch '^[a-f0-9]{64}$') { throw 'Invalid source credential.' }
        $exp='otlp_http/'+$id
        $exports[$exp]=@{
            logs_endpoint=('http://127.0.0.1:47291/jarvis/otlp/'+$id+'/v1/logs');encoding='json';compression='none';headers=@{Authorization=('Bearer '+$key)};timeout='10s'
            retry_on_failure=@{enabled=$true;initial_interval='1s';max_interval='15s';max_elapsed_time='0s'}
            sending_queue=@{enabled=$true;storage='file_storage';queue_size=8192;num_consumers=1;block_on_overflow=$true;batch=@{sizer='items';min_size=4;max_size=4;flush_timeout='200ms'}}
        }
        if ($source.kind -ceq 'windows-processes') {
            $pipelines['logs/'+$id]=@{receivers=@('windows_event_log/sysmon','windows_event_log/exit');processors=@('transform/windows_arguments');exporters=@($exp)}
        } else {
            $pattern=ConvertTo-Json -InputObject ('^'+[Regex]::Escape($source.target.root)+'(/|$)') -Compress
            $conditions=@(foreach ($event in @('process_exec','process_exit')) {
                $bodyPath='log.body["'+$event+'"]'
                '(IsMap(log.body) and IsMap('+$bodyPath+') and IsMap('+$bodyPath+'["process"]) and IsString('+$bodyPath+'["process"]["cwd"]) and IsMatch('+$bodyPath+'["process"]["cwd"], '+$pattern+') and '+$bodyPath+'["process"]["uid"] == '+([string]$source.target.uid)+')'
            })
            $proc='filter/'+$id
            $processors[$proc]=@{error_mode='propagate';log_conditions=@('log.body != "jarvis:incomplete" and not ('+($conditions -join ' or ')+')')}
            $pipelines['logs/'+$id]=@{receivers=@('filelog/tetragon');processors=@('transform/tetragon_incomplete',$proc);exporters=@($exp)}
        }
    }
    $config=@{extensions=@{file_storage=@{directory=[string]$Plan.storage;fsync=$true;max_size=268435456}};receivers=$receivers;processors=$processors;exporters=$exports;service=@{extensions=@('file_storage');telemetry=@{metrics=@{level='none'};logs=@{level='error'}};pipelines=$pipelines}}
    [IO.File]::WriteAllText($OutputFile,(ConvertTo-Json -InputObject $config -Depth 25 -Compress),[Text.UTF8Encoding]::new($false))
}
