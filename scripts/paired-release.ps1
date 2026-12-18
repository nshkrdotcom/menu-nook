# Paired releases use committed sources. Feature tests stage the working tree.
# Source-only staging; retain Mix's own incremental dependency/build manifests.
# Cache is local generated build state, never release identity or profile state.
function Get-NookStageSources([string]$Root, [switch]$Cache) {
    # Exclude only known generated project roots, never an arbitrary tmp/lib path.
    # A fresh committed-source stage must not contain any of these directories.
    $generated = @('examples/desktop/_build','examples/desktop/deps','examples/desktop/tmp',
        'sdk/provider/_build','sdk/provider/deps',
        'examples/desktop/vendor/jarvis/_build','examples/desktop/vendor/jarvis/deps')
    $rootItem = Get-Item -LiteralPath $Root -ErrorAction Stop
    if ($rootItem.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Unexpected stage root link.' }
    $base = $rootItem.FullName
    $files = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::OrdinalIgnoreCase)
    $pending = [Collections.Generic.Stack[string]]::new()
    $pending.Push($base)
    while ($pending.Count) {
        $directory = $pending.Pop()
        foreach ($entry in Get-ChildItem -LiteralPath $directory -Force -ErrorAction Stop) {
            if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Unexpected stage link.' }
            $relative = $entry.FullName.Substring($base.Length + 1)
            if ($relative.Replace('\','/') -in $generated) {
                if (!$Cache) { throw "Unexpected generated path in fresh stage: $relative" }
                if (!$entry.PSIsContainer) { throw "Expected generated directory, found file: $relative" }
                continue
            }
            if ($entry.PSIsContainer) { $pending.Push($entry.FullName) }
            else { $files.Add($relative, $entry.FullName) }
        }
    }
    return ,$files
}

function Sync-NookBuildStage([string]$Root, [string]$FreshDesktop, [string]$CacheDirectory) {
    $fresh = Split-Path (Split-Path $FreshDesktop)
    $cache = [IO.Path]::GetFullPath($CacheDirectory)
    if ((Split-Path $cache) -ne (Join-Path $Root 'out') -or
        (Split-Path $cache -Leaf) -notmatch '\A(?:stage-[a-f0-9]{12}|cache-desktop-(?:host|generic))\z' -or
        $fresh -eq $cache) { throw 'Invalid generated desktop cache location.' }
    if ((Get-Item -LiteralPath (Join-Path $Root 'out')).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Unexpected output link.' }
    [void](New-Item -ItemType Directory -Path $cache -Force)
    if ((Get-Item -LiteralPath $cache).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Unexpected cache link.' }
    $sources = Get-NookStageSources $fresh
    $existing = Get-NookStageSources $cache -Cache
    # This is a disposable source mirror, not a checkout. A deleted source
    # must disappear from the mirror while Mix's generated trees stay intact.
    # Preflight the entire stale set before modifying anything. Only the two
    # staged project roots are owned by this synchronizer.
    $stale = @($existing.Keys | Where-Object { !$sources.ContainsKey($_) })
    foreach ($name in $stale) {
        if ($name -notmatch '\A(?:examples\\desktop\\|sdk\\provider\\)') {
            throw "Unexpected file outside staged project roots: $name"
        }
    }
    foreach ($name in $stale) {
        Remove-Item -LiteralPath $existing[$name] -Force -ErrorAction Stop
        [void]$existing.Remove($name)
    }
    if ($stale.Count) { Write-Host "Removed $($stale.Count) superseded staged source files; retained build/dependency caches." }
    foreach ($name in $sources.Keys) {
        $source = $sources[$name]
        $target = Join-Path $cache $name
        if (!$existing.ContainsKey($name) -or (Get-FileHash -LiteralPath $source).Hash -cne (Get-FileHash -LiteralPath $target).Hash) {
            [void](New-Item -ItemType Directory -Path (Split-Path $target) -Force)
            Copy-Item -LiteralPath $source -Destination $target -Force
            (Get-Item -LiteralPath $target).LastWriteTimeUtc = [DateTime]::UtcNow
            if ((Get-FileHash -LiteralPath $source).Hash -cne (Get-FileHash -LiteralPath $target).Hash) { throw 'Stage source copy mismatch.' }
        }
    }
    Assert-NookBuildStage $fresh $cache
    Join-Path $cache 'examples\desktop'
}

function Assert-NookBuildStage([string]$Fresh, [string]$Cache) {
    $a = Get-NookStageSources $Fresh
    $b = Get-NookStageSources $Cache -Cache
    if ($a.Count -ne $b.Count) { throw 'Cached stage source inventory mismatch.' }
    foreach ($name in $a.Keys) {
        if (!$b.ContainsKey($name) -or (Get-FileHash -LiteralPath $a[$name]).Hash -cne (Get-FileHash -LiteralPath $b[$name]).Hash) {
            throw "Cached stage source mismatch: $name"
        }
    }
}

function Get-NookTreeDigest([string]$Directory) {
    $base = (Get-Item -LiteralPath $Directory -ErrorAction Stop).FullName
    $entries = [Collections.Generic.List[string]]::new()
    foreach ($file in Get-ChildItem -LiteralPath $base -Recurse -Force -ErrorAction Stop) {
        if ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Unexpected release link.' }
        if ($file.PSIsContainer) { continue }
        $name = $file.FullName.Substring($base.Length + 1).Replace('\','/')
        $hash = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256 -ErrorAction Stop).Hash
        $entries.Add("$hash $name")
    }
    if (!$entries.Count) { throw 'Empty release tree.' }
    $entries.Sort([StringComparer]::Ordinal)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes(($entries -join "`n"))
        [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '')
    } finally { $sha.Dispose() }
}

function Get-NookSourceRevision([string]$Root) {
    $commit = & git -C $Root rev-parse --verify HEAD
    if ($LASTEXITCODE -or $commit -cnotmatch '^[0-9a-f]{40}$') { throw 'Cannot resolve source revision.' }
    $status = & git -C $Root status --porcelain --untracked-files=no
    if ($LASTEXITCODE -or $status) { throw "Commit tracked source changes in $Root before building a release." }
    $commit
}

function Export-NookSource([string]$Root, [string]$Revision, [string]$Target) {
    $archive = "$Target.zip"
    & git -C $Root archive --format=zip "--output=$archive" $Revision
    if ($LASTEXITCODE) { throw 'Source archive failed.' }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::ExtractToDirectory($archive, $Target)
}

function Assert-NookJarvisRevision($Pair, [string]$Revision) {
    if ($Revision -cnotmatch '\A[0-9a-f]{40}\z' -or $Pair.commit -cne $Revision) {
        throw 'Jarvis HEAD differs from the pinned revision.'
    }
}

function New-NookReleaseStage([string]$Root, [string]$JarvisRoot) {
    $nook = Get-NookSourceRevision $Root
    $jarvis = Get-NookSourceRevision $JarvisRoot
    $id = [guid]::NewGuid().ToString('N').Substring(0,12)
    $work = Join-Path $Root "out\src-$id"
    [void](New-Item -ItemType Directory -Path $work -ErrorAction Stop)
    $source = Join-Path $work 'n'
    $sibling = Join-Path $work 'j'
    Export-NookSource $Root $nook $source
    $pair = Get-Content -LiteralPath "$source\jarvis-pair.json" -Raw | ConvertFrom-Json
    Assert-NookJarvisRevision $pair $jarvis
    Export-NookSource $JarvisRoot $jarvis $sibling
    $contract = Get-Content -LiteralPath "$sibling\apps\jarvis\priv\contract.json" -Raw | ConvertFrom-Json
    foreach ($field in 'package','evidence','journal','receipt') {
        if (!$contract.$field -or $contract.$field -cne $pair.contract.$field) { throw "Unexpected Jarvis $field version." }
    }
    $path = & "$source\scripts\stage-desktop.ps1" -JarvisRoot $sibling
    $package = Join-Path $path 'vendor\jarvis'
    $output = Join-Path $Root "out\pair-$id"
    [void](New-Item -ItemType Directory -Path $output -ErrorAction Stop)
    [pscustomobject]@{
        Desktop = $path
        Source = $source
        Output = $output
        Id = $id
        Fields = [ordered]@{
            Target = 'host'
            Nook = $nook
            Jarvis = $jarvis
            Contract = (Get-FileHash -LiteralPath "$package\priv\contract.json").Hash
            DesktopLock = (Get-FileHash -LiteralPath "$path\mix.lock").Hash
            JarvisLock = (Get-FileHash -LiteralPath "$package\mix.lock").Hash
            Package = Get-NookTreeDigest $package
        }
    }
}

function Assert-NookRelease([string]$Output, $ExpectedPair) {
    $manifest = Join-Path $Output 'pair.psd1'
    $tray = Join-Path $Output 'menu-nook.exe'
    & "$PSScriptRoot\sign.ps1" -Path $manifest,$tray -VerifyOnly
    $data = Import-PowerShellDataFile -LiteralPath $manifest
    if ($ExpectedPair) { Assert-NookJarvisRevision $ExpectedPair $data.Jarvis }
    if ($data.Target -cne 'host' -or $data.Nook -cnotmatch '^[a-f0-9]{40}$' -or
        $data.Jarvis -cnotmatch '^[a-f0-9]{40}$') { throw 'Invalid release identity.' }
    foreach ($field in 'Contract','DesktopLock','JarvisLock','Package','Native','Provider') {
        if ($data[$field] -cnotmatch '^[A-F0-9]{64}$') { throw "Invalid $field digest." }
    }
    if ($data.Native -cne (Get-FileHash -LiteralPath $tray).Hash -or
        $data.Provider -cne (Get-NookTreeDigest "$Output\desktop-provider")) {
        throw 'Release bytes differ from signed manifest.'
    }
}

# Native build output may be reused only from a signed ancestor with unchanged inputs.
function Get-NookReusableNative([string]$Root) {
    $pointer = Join-Path $Root 'out\paired-release.txt'
    if (!(Test-Path -LiteralPath $pointer -PathType Leaf)) { return }
    $id = [IO.File]::ReadAllText($pointer).Trim()
    if ($id -cnotmatch '\A[a-f0-9]{12}\z') { throw 'Invalid previous signed release selection.' }
    $previous = Join-Path $Root "out\pair-$id"
    if (!(Test-Path -LiteralPath "$previous\pair.psd1" -PathType Leaf)) { return }
    $manifest = Import-PowerShellDataFile -LiteralPath "$previous\pair.psd1"
    if ($manifest.Nook -cnotmatch '^[a-f0-9]{40}$') { throw 'Invalid previous native revision.' }
    $head = & git -C $Root rev-parse HEAD
    if ($LASTEXITCODE) { throw 'Cannot resolve native build revision.' }
    & git -C $Root merge-base --is-ancestor $manifest.Nook $head
    if ($LASTEXITCODE -eq 1) { return }
    if ($LASTEXITCODE) { throw 'Cannot verify native ancestor.' }
    $inputs = @('build.ps1','src','res','vendor','assets','protocol','app.manifest','scripts/sign.ps1','integrations/profile-security.c')
    & git -C $Root diff --quiet $manifest.Nook -- @inputs
    if ($LASTEXITCODE -eq 1) { return }
    if ($LASTEXITCODE) { throw 'Cannot compare native source inputs.' }
    $untracked = @(& git -C $Root ls-files --others --exclude-standard -- @inputs)
    if ($LASTEXITCODE) { throw 'Cannot inspect native source inputs.' }
    if ($untracked.Count) { return }
    Assert-NookRelease $previous
    $previous
}

function Publish-NookRelease($Stage, [string]$ReuseNativeFrom) {
    $output = $Stage.Output
    $tray = Join-Path $output 'menu-nook.exe'
    if ($ReuseNativeFrom) {
        $old = [IO.Path]::GetFullPath($ReuseNativeFrom)
        $outRoot = Split-Path $output
        if ((Split-Path $old) -ne $outRoot -or (Split-Path $old -Leaf) -notmatch '\Apair-[a-f0-9]{12}\z') {
            throw 'Native reuse must reference an existing signed pair in this checkout.'
        }
        Assert-NookRelease $old
        $oldManifest = Import-PowerShellDataFile -LiteralPath "$old\pair.psd1"
        $repo = Split-Path $outRoot
        & git -C $repo merge-base --is-ancestor $oldManifest.Nook $Stage.Fields.Nook
        if ($LASTEXITCODE) { throw 'Native reuse source is not an ancestor.' }
        & git -C $repo diff --quiet $oldManifest.Nook $Stage.Fields.Nook -- build.ps1 src res vendor assets protocol app.manifest scripts/sign.ps1 integrations/profile-security.c
        if ($LASTEXITCODE) { throw 'Native build inputs changed; build the native executable instead.' }
        Copy-Item -LiteralPath "$old\menu-nook.exe" -Destination $tray
        if ((Get-FileHash -LiteralPath $tray).Hash -cne $oldManifest.Native) { throw 'Reused native executable mismatch.' }
        Write-Host 'Reused unchanged, signed native executable.'
    } else {
        & "$($Stage.Source)\build.ps1" | Out-Host
        Copy-Item -LiteralPath "$($Stage.Source)\out\menu-nook.exe" -Destination $tray
    }
    $tools = Join-Path $output 'desktop-provider\bin'
    $reuseTools = $null
    $pointer = Join-Path (Split-Path $output) 'paired-release.txt'
    if (Test-Path -LiteralPath $pointer -PathType Leaf) {
        $id = [IO.File]::ReadAllText($pointer).Trim()
        if ($id -cmatch '^[a-f0-9]{12}$') {
            $previous = Join-Path (Split-Path $output) "pair-$id"
            Assert-NookRelease $previous
            $candidate = Join-Path $previous 'desktop-provider\bin'
            $old = Import-PowerShellDataFile -LiteralPath "$previous\pair.psd1"
            & git -C (Split-Path (Split-Path $output)) diff --quiet $old.Nook $Stage.Fields.Nook -- integrations/observation/upstream.ps1
            if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath "$candidate\watchexec.exe")) { $reuseTools = $candidate }
        }
    }
    & "$($Stage.Source)\integrations\build-workstation.ps1" -Destination $tools -ReuseToolsFrom $reuseTools
    $security = if ($ReuseNativeFrom) { Join-Path $ReuseNativeFrom 'desktop-provider\bin\profile-security.exe' } else { Join-Path $Stage.Source 'out\profile-security.exe' }
    Copy-Item -LiteralPath $security -Destination $tools
    $Stage.Fields.Native = (Get-FileHash -LiteralPath $tray).Hash
    $Stage.Fields.Provider = Get-NookTreeDigest "$output\desktop-provider"
    $manifest = Join-Path $output 'pair.psd1'
    $rows = foreach ($field in $Stage.Fields.GetEnumerator()) { "    $($field.Key) = '$($field.Value)'" }
    Set-Content -LiteralPath $manifest -Value (@('@{') + $rows + @('}')) -Encoding Unicode
    & "$PSScriptRoot\sign.ps1" -Path $manifest
    Assert-NookRelease $output
    $pointer = Join-Path (Split-Path $output) 'paired-release.txt'
    $pending = "$pointer.$($Stage.Id)"
    [IO.File]::WriteAllText($pending, $Stage.Id)
    if (Test-Path -LiteralPath $pointer) { [IO.File]::Replace($pending, $pointer, [NullString]::Value) }
    else { [IO.File]::Move($pending, $pointer) }
    Write-Host "Verified signed release $output for Nook $($Stage.Fields.Nook) and Jarvis $($Stage.Fields.Jarvis)"
}

function Get-NookPairedRelease([string]$Root) {
    $id = Get-Content -Raw -LiteralPath "$Root\out\paired-release.txt" -ErrorAction Stop
    if ($id -cnotmatch '\A[0-9a-f]{12}\z') { throw 'Invalid paired release selection.' }
    $output = Join-Path $Root "out\pair-$id"
    $pair = Get-Content -LiteralPath "$Root\jarvis-pair.json" -Raw -ErrorAction Stop | ConvertFrom-Json
    if (!$pair.commit) { throw 'Missing pair revision.' }
    Assert-NookRelease $output $pair
    $output
}

function Get-NookReleaseRoot([string]$Root, [string]$Enrolled) {
    $generic = Join-Path $Root 'out\desktop-provider'
    if (!$Enrolled) { throw 'Missing enrolled release root.' }
    if ($Enrolled -eq $generic) { return $generic }
    $directory = Split-Path $Enrolled
    if ((Split-Path $directory -Leaf) -cnotmatch '\Apair-[0-9a-f]{12}\z' -or
        (Split-Path $directory) -ne (Join-Path $Root 'out') -or
        (Split-Path $Enrolled -Leaf) -ne 'desktop-provider') {
        throw 'Desktop release must belong to this checkout.'
    }
    $Enrolled
}
