<#
.SYNOPSIS
Builds the Kara release of one upstream VODKA tag (run by .github/workflows/kara-release.yml).
.DESCRIPTION
1. Cherry-picks the commits of branch `kara` (every subject ends in "(Kara)") onto the upstream tag.
   A conflict stops the build: no release is better than a release without the patches.
2. Downloads the official vodka-win64.zip of that tag and checks it against the official SHA256SUMS.txt.
3. Checks that the 11 RT programs Kara's fix replaces are still the stock ones the fix was made from.
4. Runs the larp-hle tests (the input patches live there), then upstream's scripts/build-release.ps1,
   which builds vodka.exe and vodka-launcher.exe as a pair (same build ID, release flags).
5. Packs the official zip again with only these files replaced: vodka.exe, vodka-launcher.exe and the
   11 RT-fix shaders (kara/rtfix, the bytes tested in game). Every other file stays byte for byte official.
Writes vodka-win64.zip, SHA256SUMS.txt, notes.md and build.json into -Out.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('^v\d+\.\d+\.\d+$')][string]$Tag,
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{40}$')][string]$Kara,
    [string]$Source = 'src',
    [string]$Out = 'out',
    [string]$Upstream = 'skuza-oss/vodka',
    [string]$Fork = 'alexander-zolkin/vodka',
    [switch]$SkipTests
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$Source = (Resolve-Path -LiteralPath $Source).ProviderPath
New-Item -ItemType Directory -Force -Path $Out | Out-Null
$Out = (Resolve-Path -LiteralPath $Out).ProviderPath
$rtfix = Join-Path $PSScriptRoot 'rtfix'
$version = $Tag.Substring(1)
$identity = @{
    GIT_AUTHOR_NAME = 'Alexander Zolkin'; GIT_AUTHOR_EMAIL = '7412935+alexander-zolkin@users.noreply.github.com'
    GIT_COMMITTER_NAME = 'Alexander Zolkin'; GIT_COMMITTER_EMAIL = '7412935+alexander-zolkin@users.noreply.github.com'
}
foreach ($name in $identity.Keys) { Set-Item -LiteralPath "Env:$name" -Value $identity[$name] }

function Step([string]$text) { Write-Host "::group::$text" }
# Job logs need a sign-in; annotations do not. Put failures there too.
function Write-Annotation([string]$text) {
    $message = $text.Replace('%', '%25').Replace("`r", '').Replace("`n", '%0A')
    if ($message.Length -gt 6000) { $message = $message.Substring($message.Length - 6000) }
    Write-Host "::error title=Kara release::$message"
}
function EndStep { Write-Host '::endgroup::' }

$logs = Join-Path $Out 'logs'
New-Item -ItemType Directory -Force -Path $logs | Out-Null

# Native commands write progress to stderr; judge them by exit code only.
# The third argument keeps the whole output in out/logs (uploaded by the workflow).
function Invoke-Native([string]$what, [scriptblock]$command, [string]$log) {
    $preference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $lines = @(& $command 2>&1 | ForEach-Object { "$_" }) } finally { $ErrorActionPreference = $preference }
    $code = $LASTEXITCODE
    if ($log) { [IO.File]::WriteAllLines((Join-Path $logs $log), [string[]]$lines) }
    if ($code -ne 0) {
        $lines | Select-Object -Last 80 | ForEach-Object { Write-Host $_ }
        Write-Annotation ("$what failed with exit code $code. Last lines:`n" + (($lines | Select-Object -Last 40) -join "`n"))
        throw "$what failed with exit code $code."
    }
    $lines
}
# (Not "Git": PowerShell names are case-insensitive, so `git` inside would call itself.)
function Invoke-Git {
    $gitArgs = $args
    Invoke-Native "git $($gitArgs -join ' ')" { git.exe -C $Source @gitArgs }
}

function Get-Sha256([string]$path) {
    $sha = [Security.Cryptography.SHA256]::Create()
    $stream = [IO.File]::OpenRead($path)
    try { [BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-', '').ToLowerInvariant() }
    finally { $stream.Dispose(); $sha.Dispose() }
}

function Get-BuildIds([string]$path) {
    $text = [Text.Encoding]::GetEncoding(28591).GetString([IO.File]::ReadAllBytes($path))
    @([regex]::Matches($text, 'VODKA-BUILD-ID:([0-9a-f]{12}-\d{14});') | ForEach-Object { $_.Groups[1].Value } |
        Select-Object -Unique)
}

# ---------------------------------------------------------------- 1. sources
Step "Sources: $Upstream $Tag + kara $($Kara.Substring(0, 12))"
$remotes = @(Invoke-Git remote)
if ($remotes -notcontains 'upstream') { Invoke-Git remote add upstream "https://github.com/$Upstream.git" | Out-Null }
Invoke-Git fetch --no-tags upstream "+refs/tags/${Tag}:refs/upstream-tags/$Tag" | Out-Null
$base = (Invoke-Git rev-parse "refs/upstream-tags/$Tag^{commit}" | Select-Object -Last 1).Trim()
Invoke-Git cat-file -e "$Kara^{commit}" | Out-Null
$mergeBase = (Invoke-Git merge-base $Kara $base | Select-Object -Last 1).Trim()
$patches = @(Invoke-Git rev-list --reverse --no-merges "$mergeBase..$Kara" | Where-Object { $_ -match '^[0-9a-f]{40}$' })
if (-not $patches.Count) { throw "Branch kara ($Kara) has no commits on top of $Tag." }
if ($patches.Count -gt 20) { throw "Branch kara has $($patches.Count) commits over its merge base with $Tag; expected only Kara patches." }
$patchInfo = foreach ($patch in $patches) {
    $subject = (Invoke-Git log -1 --format=%s $patch | Select-Object -Last 1).Trim()
    if ($subject -notmatch '\(Kara\)$') { throw "Commit $patch '$subject' is not a Kara patch (subject must end in '(Kara)')." }
    [pscustomobject]@{ Sha = $patch; Subject = $subject }
}
Invoke-Git -c advice.detachedHead=false checkout --force --detach $base | Out-Null
Invoke-Git clean -ffdq -e target -e launcher/node_modules | Out-Null
foreach ($patch in $patchInfo) {
    $preference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $output = & git.exe -C $Source cherry-pick $patch.Sha 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = $preference
    if ($code -ne 0) {
        $conflicts = @(& git.exe -C $Source diff --name-only --diff-filter=U)
        & git.exe -C $Source cherry-pick --abort 2>&1 | Out-Null
        $output | ForEach-Object { Write-Host "$_" }
        throw "Kara patch $($patch.Sha.Substring(0, 7)) '$($patch.Subject)' does not apply to $Tag. Conflicts: $($conflicts -join ', '). Rebase branch kara onto $Tag by hand."
    }
    Write-Host "picked $($patch.Sha.Substring(0, 7)) $($patch.Subject)"
}
$built = (Invoke-Git rev-parse HEAD | Select-Object -Last 1).Trim()
EndStep

# The launcher's web UI needs the pnpm version upstream's own CI uses for this tag.
Step 'pnpm'
$pnpmVersion = '11.21.0'
$checkYml = Join-Path $Source '.github\workflows\check.yml'
if ((Test-Path -LiteralPath $checkYml) -and ((Get-Content -Raw -LiteralPath $checkYml) -match 'pnpm@(\d+\.\d+\.\d+)')) {
    $pnpmVersion = $Matches[1]
}
Invoke-Native "npm install pnpm@$pnpmVersion" { npm install --global "pnpm@$pnpmVersion" } 'pnpm.log' | Out-Null
Write-Host "pnpm $pnpmVersion"
EndStep
# ---------------------------------------------------------------- 2. official package
Step "Official $Tag package"
$official = Join-Path $Out 'official'
New-Item -ItemType Directory -Force -Path $official | Out-Null
Invoke-Native 'gh release download' {
    gh release download $Tag --repo $Upstream --pattern vodka-win64.zip --pattern SHA256SUMS.txt --dir $official --clobber
} | Out-Null
$officialZip = Join-Path $official 'vodka-win64.zip'
$line = Get-Content -LiteralPath (Join-Path $official 'SHA256SUMS.txt') |
    Where-Object { $_ -match '^([0-9a-fA-F]{64})\s+\*?vodka-win64\.zip\s*$' } | Select-Object -First 1
if (-not $line) { throw "Official SHA256SUMS.txt of $Tag has no vodka-win64.zip line." }
$officialSha = ($line -split '\s+')[0].ToLowerInvariant()
if ((Get-Sha256 $officialZip) -ne $officialSha) { throw "Official vodka-win64.zip of $Tag does not match its SHA256SUMS.txt." }
Write-Host "official vodka-win64.zip $officialSha"
EndStep

# ---------------------------------------------------------------- 3. RT fix still fits
Step 'RT fix: stock programs unchanged'
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
$sums = Get-Content -LiteralPath (Join-Path $rtfix 'SHA256SUMS.txt') | Where-Object { $_ -match '^[0-9a-f]{64}  (stock|fixed)/' }
$stock = @{}; $fixed = @{}
foreach ($entry in $sums) {
    $hash, $path = $entry -split '  ', 2
    $kind, $name = $path -split '/', 2
    if ($kind -eq 'stock') { $stock[$name] = $hash } else { $fixed[$name] = $hash }
}
if ($stock.Count -ne 11 -or $fixed.Count -ne 11) { throw "kara/rtfix/SHA256SUMS.txt must list 11 stock and 11 fixed shaders." }
$archive = [IO.Compression.ZipFile]::OpenRead($officialZip)
try {
    $byName = @{}
    foreach ($entry in $archive.Entries) { $byName[$entry.FullName] = $entry }
    foreach ($name in $stock.Keys) {
        $entry = $byName["shader-replace/$name"]
        if (-not $entry) { throw "Official $Tag no longer ships shader-replace/$name. The RT fix must be redone." }
        $memory = New-Object IO.MemoryStream
        $stream = $entry.Open(); try { $stream.CopyTo($memory) } finally { $stream.Dispose() }
        $sha = [Security.Cryptography.SHA256]::Create()
        $hash = [BitConverter]::ToString($sha.ComputeHash($memory.ToArray())).Replace('-', '').ToLowerInvariant()
        if ($hash -ne $stock[$name]) { throw "Upstream $Tag changed RT program $name. The RT fix must be redone before a Kara release." }
        $file = Join-Path $rtfix $name
        if ((Get-Sha256 $file) -ne $fixed[$name]) { throw "kara/rtfix/$name does not match its recorded hash." }
    }
} finally { $archive.Dispose() }
Write-Host '11/11 stock RT programs unchanged; tested replacements present.'
EndStep

# ---------------------------------------------------------------- 4. tests and build
if (-not $SkipTests) {
    Step 'cargo test -p larp-hle'
    Push-Location $Source
    try {
        Invoke-Native 'cargo test -p larp-hle' { cargo test --locked -p larp-hle } 'test-larp-hle.log' |
            Where-Object { $_ -match '^test result|FAILED|panicked' } | ForEach-Object { Write-Host $_ }
    } finally { Pop-Location }
    EndStep
}

Step 'scripts/build-release.ps1 -SkipInstaller'
Invoke-Native 'build-release.ps1' {
    powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Source 'scripts\build-release.ps1') -SkipInstaller
} 'build-release.log' | Select-Object -Last 5 | ForEach-Object { Write-Host $_ }
$dist = Join-Path $Source 'dist\vodka-win64'
$exe = Join-Path $dist 'vodka.exe'
$launcher = Join-Path $dist 'vodka-launcher.exe'
$ids = @(@(Get-BuildIds $exe) + @(Get-BuildIds $launcher) | Select-Object -Unique)
if ($ids.Count -ne 1 -or -not $ids[0].StartsWith($built.Substring(0, 12) + '-')) {
    throw "vodka.exe and vodka-launcher.exe do not carry one build ID of $built ($($ids -join ', '))."
}
$buildId = $ids[0]
$cargoToml = Get-Content -Raw -LiteralPath (Join-Path $Source 'launcher\src-tauri\Cargo.toml')
if ($cargoToml -notmatch '(?m)^version\s*=\s*"([^"]+)"') { throw 'Launcher version not found.' }
if ($Matches[1] -ne $version) { throw "Launcher version $($Matches[1]) differs from tag $Tag." }
EndStep

# ---------------------------------------------------------------- 5. package
Step 'Package'
$zip = Join-Path $Out 'vodka-win64.zip'
if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force }
$replace = @{ 'vodka.exe' = $exe; 'vodka-launcher.exe' = $launcher }
foreach ($name in $fixed.Keys) { $replace["shader-replace/$name"] = Join-Path $rtfix $name }
# (PowerShell names are case-insensitive: keep these apart from $Source and $Out.)
$officialArchive = [IO.Compression.ZipFile]::OpenRead($officialZip)
$karaArchive = [IO.Compression.ZipFile]::Open($zip, [IO.Compression.ZipArchiveMode]::Create)
$used = @{}
try {
    foreach ($entry in $officialArchive.Entries) {
        if ($entry.FullName.EndsWith('/')) { continue }
        $copy = $karaArchive.CreateEntry($entry.FullName, [IO.Compression.CompressionLevel]::Optimal)
        $copy.LastWriteTime = $entry.LastWriteTime
        $sink = $copy.Open()
        try {
            if ($replace.ContainsKey($entry.FullName)) {
                $feed = [IO.File]::OpenRead($replace[$entry.FullName]); $used[$entry.FullName] = $true
            } else {
                $feed = $entry.Open()
            }
            try { $feed.CopyTo($sink) } finally { $feed.Dispose() }
        } finally { $sink.Dispose() }
    }
} finally { $karaArchive.Dispose(); $officialArchive.Dispose() }
$missing = @($replace.Keys | Where-Object { -not $used[$_] })
if ($missing) { throw "Official zip has no entry for: $($missing -join ', ')." }

# Check what was zipped.
$check = Join-Path $Out 'check'
if (Test-Path -LiteralPath $check) { Remove-Item -LiteralPath $check -Recurse -Force }
[IO.Compression.ZipFile]::ExtractToDirectory($zip, $check)
foreach ($name in $replace.Keys) {
    if ((Get-Sha256 (Join-Path $check $name)) -ne (Get-Sha256 $replace[$name])) { throw "Zipped $name differs from its source." }
}
$zipIds = @(@(Get-BuildIds (Join-Path $check 'vodka.exe')) + @(Get-BuildIds (Join-Path $check 'vodka-launcher.exe')) | Select-Object -Unique)
if ($zipIds.Count -ne 1 -or $zipIds[0] -ne $buildId) { throw 'Zipped programs lost their shared build ID.' }
Remove-Item -LiteralPath $check -Recurse -Force
$zipSha = Get-Sha256 $zip
Set-Content -LiteralPath (Join-Path $Out 'SHA256SUMS.txt') -Value "$zipSha  vodka-win64.zip" -Encoding ascii
Write-Host "vodka-win64.zip $zipSha ($((Get-Item -LiteralPath $zip).Length) bytes), build $buildId"
EndStep

# ---------------------------------------------------------------- 6. notes
$upstreamUrl = "https://github.com/$Upstream/releases/tag/$Tag"
$upstreamBody = (Invoke-Native 'gh release view' { gh release view $Tag --repo $Upstream --json body --jq .body }) -join "`n"
$karaList = ($patchInfo | ForEach-Object {
    "- [``$($_.Sha.Substring(0, 7))``](https://github.com/$Fork/commit/$($_.Sha)) $($_.Subject)"
}) -join "`n"
$notes = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'notes.md'), [Text.Encoding]::UTF8)
$notes = $notes.Replace('{TAG}', $Tag).Replace('{UPSTREAM_URL}', $upstreamUrl).Replace('{BASE}', $base.Substring(0, 7)).
    Replace('{KARA_COMMITS}', $karaList).Replace('{BUILT}', $built.Substring(0, 12)).Replace('{BUILD_ID}', $buildId).
    Replace('{OFFICIAL_SHA}', $officialSha).Replace('{UPSTREAM_BODY}', $upstreamBody.Trim())
[IO.File]::WriteAllText((Join-Path $Out 'notes.md'), $notes, (New-Object Text.UTF8Encoding $false))
[ordered]@{
    tag = $Tag; upstream = $Upstream; base = $base; kara = $Kara; patches = @($patchInfo.Sha); built = $built
    buildId = $buildId; officialZipSha256 = $officialSha; zipSha256 = $zipSha
} | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $Out 'build.json') -Encoding ascii
Remove-Item -LiteralPath $official -Recurse -Force
Write-Host "Kara $Tag ready in $Out"