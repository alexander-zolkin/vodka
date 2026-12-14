# Kara's opaque-ray patch (larpcity/larp #3813) for one VODKA/Bandaid replacement shader:
# every RayQuery<flags> -> RayQuery<OPAQUE_RAYS(flags)>, every TraceRayInline flags -> force_opaque(flags),
# except queries whose template culls non-opaque geometry already. Header as in rtfix/vodka-0.6.3.
# opq.ps1 <in.hlsl> <out.hlsl>   (prints the count of wrapped templates and calls)
param([string]$In, [string]$Out)
$ErrorActionPreference = 'Stop'
$text = [IO.File]::ReadAllText($In)
$nl = if ($text.Contains("`r`n")) { "`r`n" } else { "`n" }
$lines = $text -split "`r?`n", -1
$header = @(
  '// kara: always the opaque-ray build of this program (larpcity/larp #3813, #486): every ray query traces all',
  '// geometry as opaque (RAY_FLAG_FORCE_OPAQUE set, FORCE_NON_OPAQUE cleared); queries with CULL_NON_OPAQUE are left as they are.',
  '#define OPAQUE_RAYS(f) (((f) & ~2u) | 1u)',
  'uint force_opaque(uint f) { return OPAQUE_RAYS(f); }')
$skip = @{}
$nt = 0; $nc = 0; $kept = 0
for ($i = 0; $i -lt $lines.Count; $i++) {
  $l = $lines[$i]
  $m = [regex]::Match($l, '^(\s*(?:static\s+)?)RayQuery<(.+)>(\s+)(\w+)(\s*;.*)$')
  if ($m.Success) {
    $flags = $m.Groups[2].Value; $name = $m.Groups[4].Value
    if ($flags -match 'CULL_NON_OPAQUE' -or $flags -match '^OPAQUE_RAYS\(') { $skip[$name] = $true; $kept++; continue }
    $skip[$name] = $false
    $lines[$i] = $m.Groups[1].Value + 'RayQuery<OPAQUE_RAYS(' + $flags + ')>' + $m.Groups[3].Value + $name + $m.Groups[5].Value
    $nt++; continue
  }
  $m = [regex]::Match($l, '^(\s*)(\w+)\.TraceRayInline\(([^,]+),\s*(.+),\s*([^,]+),\s*([^,]+)\);(.*)$')
  if ($m.Success) {
    $name = $m.Groups[2].Value; $flags = $m.Groups[4].Value
    if (-not $skip.ContainsKey($name)) { throw "line $($i+1): TraceRayInline on $name before its RayQuery" }
    if ($skip[$name] -or $flags -match 'CULL_NON_OPAQUE' -or $flags -match '^force_opaque\(') { continue }
    $lines[$i] = $m.Groups[1].Value + $name + '.TraceRayInline(' + $m.Groups[3].Value + ', force_opaque(' + $flags + '), ' + $m.Groups[5].Value + ', ' + $m.Groups[6].Value + ');' + $m.Groups[7].Value
    $nc++; continue
  }
  if ($l -match 'TraceRayInline\(' -or $l -match 'RayQuery<') { throw "line $($i+1): unrecognised ray query form: $($l.Trim())" }
}
$outText = ($header -join $nl) + $nl + ($lines -join $nl)
[IO.File]::WriteAllText($Out, $outText, (New-Object Text.UTF8Encoding($false)))
"{0}: {1} templates, {2} calls wrapped, {3} left (cull non-opaque)" -f (Split-Path $In -Leaf), $nt, $nc, $kept