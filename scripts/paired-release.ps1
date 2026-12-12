# Paired releases use committed sources. Feature tests stage the working tree.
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

function Publish-NookRelease($Stage) {
    $output = $Stage.Output
    & "$($Stage.Source)\build.ps1" | Out-Host
    $tray = Join-Path $output 'menu-nook.exe'
    Copy-Item -LiteralPath "$($Stage.Source)\out\menu-nook.exe" -Destination $tray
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
    if (Test-Path -LiteralPath $pointer) { [IO.File]::Replace($pending, $pointer, "$output\previous.txt") }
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
