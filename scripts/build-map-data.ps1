<#
  Builds the public Atmos air quality / UV map site: US only, public-domain US government data.
    EPA AirNow reporting areas (AQI now, yesterday, forecasts)   https://files.airnowtech.org/airnow/today/reportingarea.dat
    EPA Envirofacts UV Index daily forecast by ZIP                 https://data.epa.gov/dmapservice/getEnvirofactsUVDAILY/ZIP/{zip}/JSON
    NIFC WFIGS current wildfire incidents                         https://data-nifc.opendata.arcgis.com/
    NOAA Hazard Mapping System smoke polygons                     https://www.ospo.noaa.gov/products/land/hms.html
    US Census ZCTA gazetteer (ZIP code centroids)                 https://www.census.gov/geographies/reference-files/time-series/geo/gazetteer-files.html

  Writes to -OutDir: air_public.json, zip_index.json, states.json, index.html (preview page), embed.html (paste into the website).
  Runs on Windows PowerShell 5.1 and PowerShell 7 (the GitHub Actions runner).

  The UV forecast is issued once a day, so it is fetched only in the morning run (or when there is no earlier copy);
  other runs reuse the UV values from the copy already published at -PreviousUrl.
#>
param(
  [string]$OutDir = (Join-Path (Split-Path $PSScriptRoot -Parent) '_site'),
  [string]$PagesUrl = '',          # e.g. https://atmos-protect.github.io/atmos-map/  (embed.html reads its data from here)
  [string]$PreviousUrl = '',       # where the last published air_public.json lives; defaults to PagesUrl
  [int[]]$UvHoursUtc = @(11, 12, 13),
  [switch]$ForceUv,
  [switch]$ForceTrend,
  [int]$Threads = 8
)
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$inv = [Globalization.CultureInfo]::InvariantCulture
$utf8 = New-Object Text.UTF8Encoding $false
$repo = Split-Path $PSScriptRoot -Parent
New-Item -ItemType Directory -Force $OutDir | Out-Null
if (-not $PreviousUrl) { $PreviousUrl = $PagesUrl }
$wc = New-Object Net.WebClient
$wc.Encoding = [Text.Encoding]::UTF8
$wc.Headers.Add('User-Agent', 'atmos-map-builder')
$nowUtc = (Get-Date).ToUniversalTime()

Add-Type -TypeDefinition @'
using System;
public static class AGeo {
  public static double Miles(double lat1, double lon1, double lat2, double lon2) {
    double r = 3958.8, d2r = Math.PI / 180, dLat = (lat2 - lat1) * d2r, dLon = (lon2 - lon1) * d2r;
    double a = Math.Sin(dLat/2)*Math.Sin(dLat/2) + Math.Cos(lat1*d2r)*Math.Cos(lat2*d2r)*Math.Sin(dLon/2)*Math.Sin(dLon/2);
    return 2 * r * Math.Asin(Math.Sqrt(a));
  }
  public static bool InPolygon(double[] xs, double[] ys, double x, double y) {
    bool inside = false;
    for (int i = 0, j = xs.Length - 1; i < xs.Length; j = i++)
      if (((ys[i] > y) != (ys[j] > y)) && (x < (xs[j] - xs[i]) * (y - ys[i]) / (ys[j] - ys[i]) + xs[i])) inside = !inside;
    return inside;
  }
  public static void Nearest(double[] pLat, double[] pLon, double[] cLat, double[] cLon, int[] idx, double[] dist) {
    for (int p = 0; p < pLat.Length; p++) {
      double best = double.MaxValue; int bi = -1;
      for (int c = 0; c < cLat.Length; c++) {
        if (Math.Abs(pLat[p] - cLat[c]) > 3) continue;
        double d = Miles(pLat[p], pLon[p], cLat[c], cLon[c]);
        if (d < best) { best = d; bi = c; }
      }
      idx[p] = bi; dist[p] = best;
    }
  }
}
'@

# JSON helpers (written by hand so Windows PowerShell and PowerShell 7 give the same output)
function J($v) {
  if ($null -eq $v -or "$v" -eq '') { return 'null' }
  if ($v -is [string]) {
    $s = $v.Replace('\', '\\').Replace('"', '\"').Replace("`n", '\n').Replace("`r", '').Replace("`t", ' ').Replace('</', '<\/')
    return '"' + $s + '"'
  }
  if ($v -is [bool]) { return $(if ($v) { 'true' } else { 'false' }) }
  return ([double]$v).ToString($inv)
}

# 1. AirNow reporting areas ------------------------------------------------------------------
Write-Host 'AirNow reporting areas...'
$usStates = 'AL AK AZ AR CA CO CT DE DC FL GA HI ID IL IN IA KS KY LA ME MD MA MI MN MS MO MT NE NV NH NJ NM NY NC ND OH OK OR PA PR RI SC SD TN TX UT VT VA WA WV WI WY' -split ' '
$catFloor = @{ 'Good' = 0; 'Moderate' = 51; 'Unhealthy for Sensitive Groups' = 101; 'Unhealthy' = 151; 'Very Unhealthy' = 201; 'Hazardous' = 301 }
$areas = [ordered]@{}
foreach ($line in ($wc.DownloadString('https://files.airnowtech.org/airnow/today/reportingarea.dat') -split "`n")) {
  $r = $line.Trim().Split('|')
  if ($r.Count -lt 17 -or $r[11] -ne 'PM2.5' -or $usStates -notcontains $r[8]) { continue }
  $key = "$($r[7])|$($r[8])"
  if (-not $areas.Contains($key)) {
    $areas[$key] = [pscustomobject]@{ City = $r[7]; State = $r[8]; Lat = [double]::Parse($r[9], $inv); Lon = [double]::Parse($r[10], $inv); Now = $null; Y = $null; T = $null; Tm = $null; Uv = $null; Smoke = 'None'; Fire = ''; W = $null; Ly = $null }
  }
  $a = $areas[$key]
  $aqi = if ($r[12] -match '^\d+$') { [int]$r[12] } elseif ($catFloor.ContainsKey($r[13])) { $catFloor[$r[13]] } else { $null }
  if ($null -eq $aqi) { continue }
  switch ("$($r[5])$($r[4])") { 'Y-1' { $a.Y = $aqi } 'O0' { $a.Now = $aqi } 'F0' { $a.T = $aqi } 'F1' { $a.Tm = $aqi } }
}
$list = @($areas.Values)
Write-Host "  $($list.Count) cities"
if ($list.Count -lt 300) { throw "Only $($list.Count) AirNow cities: the source looks incomplete, not publishing." }

# 2. ZIP codes: nearest city for the lookup, nearest ZIP for each city's UV forecast ----------------
Write-Host 'Census ZIP code centroids...'
$tmp = Join-Path ([IO.Path]::GetTempPath()) 'atmos-map-zcta'
New-Item -ItemType Directory -Force $tmp | Out-Null
$zipFile = Join-Path $tmp 'zcta.zip'
$wc.DownloadFile('https://www2.census.gov/geo/docs/maps-data/data/gazetteer/2025_Gazetteer/2025_Gaz_zcta_national.zip', $zipFile)
Expand-Archive $zipFile $tmp -Force
$zl = [IO.File]::ReadAllLines((Get-ChildItem $tmp -Filter '*.txt' | Select-Object -First 1).FullName)
$n = $zl.Length - 1
$zCode = New-Object string[] $n; $zLat = New-Object double[] $n; $zLon = New-Object double[] $n
for ($i = 1; $i -le $n; $i++) { $f = $zl[$i].Split('|'); $zCode[$i - 1] = $f[0]; $zLat[$i - 1] = [double]::Parse($f[6], $inv); $zLon[$i - 1] = [double]::Parse($f[7].Trim(), $inv) }
$cLat = [double[]]($list | ForEach-Object { $_.Lat }); $cLon = [double[]]($list | ForEach-Object { $_.Lon })
$nIdx = New-Object int[] $n; $nDist = New-Object double[] $n
[AGeo]::Nearest($zLat, $zLon, $cLat, $cLon, $nIdx, $nDist)
$nearZip = @{}; $nearZipD = @{}
for ($i = 0; $i -lt $n; $i++) { $c = $nIdx[$i]; if ($c -ge 0 -and (-not $nearZipD.ContainsKey($c) -or $nDist[$i] -lt $nearZipD[$c])) { $nearZipD[$c] = $nDist[$i]; $nearZip[$c] = $zCode[$i] } }

# 3. UV forecast (EPA) in the morning run; otherwise reuse the published copy --------------------
$prev = $null
if ($PreviousUrl) { try { $prev = $wc.DownloadString(($PreviousUrl.TrimEnd('/') + '/air_public.json')) | ConvertFrom-Json } catch { $prev = $null } }
$fetchUv = $ForceUv -or ($UvHoursUtc -contains $nowUtc.Hour) -or -not $prev
if ($fetchUv) {
  Write-Host 'EPA UV forecasts...'
  $pool = [RunspaceFactory]::CreateRunspacePool(1, $Threads); $pool.Open()
  $jobs = foreach ($c in @($nearZip.Keys)) {
    $ps = [PowerShell]::Create().AddScript({
        param($zip)
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        try { (New-Object Net.WebClient).DownloadString("https://data.epa.gov/dmapservice/getEnvirofactsUVDAILY/ZIP/$zip/JSON") } catch { '' }
      }).AddArgument($nearZip[$c])
    $ps.RunspacePool = $pool
    [pscustomobject]@{ C = $c; PS = $ps; H = $ps.BeginInvoke() }
  }
  foreach ($j in $jobs) {
    $txt = ($j.PS.EndInvoke($j.H) | Out-String).Trim(); $j.PS.Dispose()
    if ($txt.StartsWith('[')) { $d = $txt | ConvertFrom-Json; if (@($d).Count -gt 0 -and "$(@($d)[0].UV_INDEX)" -match '^\d+$') { $list[$j.C].Uv = [int]@($d)[0].UV_INDEX } }
  }
  $pool.Close()
  $uvSource = 'fetched'
} else {
  $old = @{}; foreach ($pc in $prev.cities) { $old["$($pc.n)|$($pc.s)"] = $pc.uv }
  foreach ($a in $list) { $a.Uv = $old["$($a.City)|$($a.State)"] }
  $uvSource = 'reused from the morning run'
}
Write-Host "  UV: $uvSource, $(@($list | Where-Object { $null -ne $_.Uv }).Count) cities"

# 3b. Past week and the same week last year (AirNow's archived daily files), worked out once a day ------------
# W  = average PM2.5 over the last 7 days; Ly = average over the same 7 dates a year earlier (ug/m3, from daily-average AQI).
# A problem here never stops the map: the comparison is just left out.
function ConvertTo-Pm([double]$aqi) {
  foreach ($b in @(@(0, 50, 0.0, 9.0), @(51, 100, 9.1, 35.4), @(101, 150, 35.5, 55.4), @(151, 200, 55.5, 125.4), @(201, 300, 125.5, 225.4), @(301, 500, 225.5, 325.4))) {
    if ($aqi -le $b[1]) { return ($aqi - $b[0]) * ($b[3] - $b[2]) / ($b[1] - $b[0]) + $b[2] }
  }
  return 325.4
}
# Daily averages for one date: the archived file of the following day lists them as "yesterday" (type Y, offset -1).
function Get-DayAverages([datetime]$day) {
  $f = $day.AddDays(1); $out = @{}
  $u = "https://files.airnowtech.org/airnow/$($f.ToString('yyyy', $inv))/$($f.ToString('yyyyMMdd', $inv))/reportingarea.dat"
  try { $txt = $wc.DownloadString($u) } catch { Write-Host "  no archive for $($day.ToString('yyyy-MM-dd'))"; return $null }
  $want = $day.ToString('MM/dd/yy', $inv)
  foreach ($line in ($txt -split "`n")) {
    $r = $line.Trim().Split('|')
    if ($r.Count -lt 17 -or $r[11] -ne 'PM2.5' -or $r[5] -ne 'Y' -or $r[4] -ne '-1' -or $r[1] -ne $want -or $r[12] -notmatch '^\d+$') { continue }
    $out["$($r[7])|$($r[8])"] = ConvertTo-Pm ([int]$r[12])
  }
  return $out
}
function Get-WeekAverage($days, [string]$key) {
  $v = @($days | Where-Object { $_ -and $_.ContainsKey($key) } | ForEach-Object { $_[$key] })
  if ($v.Count -lt 4) { return $null }   # too few days to call it a week
  return [Math]::Round(($v | Measure-Object -Average).Average, 1)
}
$usDay = $nowUtc.AddHours(-8).Date; $trendDate = $usDay.ToString('yyyy-MM-dd', $inv); $trendOk = $false
if ($prev -and "$($prev.trendDate)" -eq $trendDate -and -not ($UvHoursUtc -contains $nowUtc.Hour) -and -not $ForceTrend) {
  $old = @{}; foreach ($pc in $prev.cities) { $old["$($pc.n)|$($pc.s)"] = $pc }
  foreach ($a in $list) { $o = $old["$($a.City)|$($a.State)"]; if ($o) { $a.W = $o.w; $a.Ly = $o.ly } }
  $trendOk = $true; Write-Host 'Past week / last year: reused from an earlier run today'
} else {
  Write-Host 'AirNow archive: past week and the same week last year...'
  try {
    $yday = @{}; foreach ($a in $list) { if ($null -ne $a.Y) { $yday["$($a.City)|$($a.State)"] = ConvertTo-Pm $a.Y } }
    $week = @($yday) + @(2..7 | ForEach-Object { Get-DayAverages $usDay.AddDays(-$_) })
    $last = @(1..7 | ForEach-Object { Get-DayAverages $usDay.AddDays(-$_).AddYears(-1) })
    foreach ($a in $list) { $k = "$($a.City)|$($a.State)"; $a.W = Get-WeekAverage $week $k; $a.Ly = Get-WeekAverage $last $k }
    $trendOk = @($week | Where-Object { $_ }).Count -ge 5 -and @($last | Where-Object { $_ }).Count -ge 5
    Write-Host "  past week: $(@($list | Where-Object { $null -ne $_.W }).Count) cities; last year: $(@($list | Where-Object { $null -ne $_.Ly }).Count) cities"
  } catch { Write-Host "  comparison skipped: $($_.Exception.Message)" }
}

# 4. Wildfires (NIFC) ---------------------------------------------------------------------------------
Write-Host 'NIFC wildfires...'
$fires = New-Object System.Collections.Generic.List[object]; $offset = 0; $epoch = [datetime]'1970-01-01'
do {
  $q = "https://services3.arcgis.com/T4QMspbfLg3qTGWY/arcgis/rest/services/WFIGS_Incident_Locations_Current/FeatureServer/0/query?where=IncidentTypeCategory%3D%27WF%27+AND+(PercentContained+IS+NULL+OR+PercentContained%3C100)&outFields=IncidentName,IncidentSize,PercentContained,POOState,FireDiscoveryDateTime&returnGeometry=true&outSR=4326&f=json&resultOffset=$offset&resultRecordCount=2000"
  $res = $wc.DownloadString($q) | ConvertFrom-Json
  foreach ($f in $res.features) {
    if ($null -eq $f.geometry) { continue }
    $at = $f.attributes
    $fires.Add([pscustomobject]@{ Name = "$($at.IncidentName)"; Acres = [double]("0$($at.IncidentSize)"); Contained = $at.PercentContained
        State = "$($at.POOState)".Replace('US-', ''); Lat = [double]$f.geometry.y; Lon = [double]$f.geometry.x
        Days = $(if ($at.FireDiscoveryDateTime) { [int]($nowUtc - $epoch.AddMilliseconds($at.FireDiscoveryDateTime)).TotalDays } else { $null }) })
  }
  $offset += 2000
} while ($res.exceededTransferLimit)
Write-Host "  $($fires.Count) active wildfires"

# 5. Smoke (NOAA HMS; today, else yesterday) ----------------------------------------------------------
Write-Host 'NOAA smoke...'
$smoke = @(); $smokeDate = ''
foreach ($d in @($nowUtc.Date, $nowUtc.Date.AddDays(-1))) {
  $u = "https://satepsanone.nesdis.noaa.gov/pub/FIRE/web/HMS/Smoke_Polygons/KML/$($d.ToString('yyyy'))/$($d.ToString('MM'))/hms_smoke$($d.ToString('yyyyMMdd')).kml"
  try { $kml = $wc.DownloadString($u); $smokeDate = $d.ToString('yyyy-MM-dd'); break } catch { $kml = $null }
}
if ($kml) {
  foreach ($m in [regex]::Matches($kml, '(?s)<Placemark>.*?Density:\s*(\w+).*?<coordinates>(.*?)</coordinates>')) {
    $xs = New-Object System.Collections.Generic.List[double]; $ys = New-Object System.Collections.Generic.List[double]
    foreach ($pt in ($m.Groups[2].Value.Trim() -split '\s+')) { $p = $pt.Split(','); if ($p.Count -ge 2) { $xs.Add([double]::Parse($p[0], $inv)); $ys.Add([double]::Parse($p[1], $inv)) } }
    if ($xs.Count -ge 3) { $smoke += [pscustomobject]@{ Density = $m.Groups[1].Value; Xs = $xs.ToArray(); Ys = $ys.ToArray() } }
  }
}
Write-Host "  $($smoke.Count) smoke areas ($smokeDate)"

# 6. Per city: smoke overhead and the nearest qualifying wildfire --------------------------------------
$rank = @{ None = 0; Light = 1; Medium = 2; Heavy = 3 }
$bigFires = @($fires | Where-Object { $_.Acres -ge 1000 -and ($null -eq $_.Contained -or $_.Contained -lt 90) })
$compass = @('N', 'NE', 'E', 'SE', 'S', 'SW', 'W', 'NW')
foreach ($a in $list) {
  foreach ($p in $smoke) { if ($rank[$p.Density] -gt $rank[$a.Smoke] -and [AGeo]::InPolygon($p.Xs, $p.Ys, $a.Lon, $a.Lat)) { $a.Smoke = $p.Density } }
  $best = $null; $bestD = 1e9
  foreach ($f in $bigFires) {
    $d = [AGeo]::Miles($a.Lat, $a.Lon, $f.Lat, $f.Lon)
    if (($d -le 150 -or ($f.State -eq $a.State -and $d -le 250)) -and $d -lt $bestD) { $best = $f; $bestD = $d }
  }
  if ($best) {
    $d2r = [Math]::PI / 180
    $y = [Math]::Sin(($best.Lon - $a.Lon) * $d2r) * [Math]::Cos($best.Lat * $d2r)
    $x = [Math]::Cos($a.Lat * $d2r) * [Math]::Sin($best.Lat * $d2r) - [Math]::Sin($a.Lat * $d2r) * [Math]::Cos($best.Lat * $d2r) * [Math]::Cos(($best.Lon - $a.Lon) * $d2r)
    $dir = $compass[[int][Math]::Round((([Math]::Atan2($y, $x) / $d2r + 360) % 360) / 45) % 8]
    $c = if ($null -ne $best.Contained) { ", $([int]$best.Contained)% contained" } else { '' }
    $age = if ($null -ne $best.Days) { ", burning $($best.Days) days" } else { '' }
    $a.Fire = "$($best.Name) fire ($('{0:N0}' -f $best.Acres) ac$c$age), $([int]$bestD) mi $dir"
  }
}

# 7. Write the site --------------------------------------------------------------------------------------
$sb = New-Object Text.StringBuilder
[void]$sb.Append('{"updated":' + (J ((Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'))) + ',"smokeDate":' + (J $smokeDate) + ',"uv":' + (J $uvSource) + ',"trendDate":' + (J $(if ($trendOk) { $trendDate } else { '' })) + ',"cities":[')
for ($c = 0; $c -lt $list.Count; $c++) {
  $a = $list[$c]; if ($c) { [void]$sb.Append(',') }
  [void]$sb.Append('{"n":' + (J $a.City) + ',"s":' + (J $a.State) + ',"la":' + (J ([Math]::Round($a.Lat, 3))) + ',"lo":' + (J ([Math]::Round($a.Lon, 3))) +
    ',"now":' + (J $a.Now) + ',"y":' + (J $a.Y) + ',"t":' + (J $a.T) + ',"tm":' + (J $a.Tm) + ',"uv":' + (J $a.Uv) + ',"sm":' + (J $a.Smoke) + ',"fire":' + (J $a.Fire) + ',"w":' + (J $a.W) + ',"ly":' + (J $a.Ly) + '}')
}
[void]$sb.Append('],"fires":[')
$pf = @($fires | Where-Object { $_.Acres -ge 100 } | Sort-Object Acres -Descending)
for ($i = 0; $i -lt $pf.Count; $i++) {
  $f = $pf[$i]; if ($i) { [void]$sb.Append(',') }
  [void]$sb.Append('{"n":' + (J $f.Name) + ',"ac":' + (J ([Math]::Round($f.Acres))) + ',"c":' + (J $f.Contained) + ',"s":' + (J $f.State) + ',"d":' + (J $f.Days) +
    ',"la":' + (J ([Math]::Round($f.Lat, 3))) + ',"lo":' + (J ([Math]::Round($f.Lon, 3))) + '}')
}
[void]$sb.Append('],"smoke":[')
for ($i = 0; $i -lt $smoke.Count; $i++) {
  $p = $smoke[$i]; if ($i) { [void]$sb.Append(',') }
  $pts = for ($k = 0; $k -lt $p.Xs.Length; $k++) { '[' + [Math]::Round($p.Xs[$k], 2).ToString($inv) + ',' + [Math]::Round($p.Ys[$k], 2).ToString($inv) + ']' }
  [void]$sb.Append('{"d":"' + $p.Density + '","r":[' + ($pts -join ',') + ']}')
}
[void]$sb.Append(']}')
[IO.File]::WriteAllText((Join-Path $OutDir 'air_public.json'), $sb.ToString(), $utf8)

$zb = New-Object Text.StringBuilder; [void]$zb.Append('{'); $first = $true; $zipCount = 0
for ($i = 0; $i -lt $n; $i++) {
  if ($nIdx[$i] -lt 0 -or $nDist[$i] -gt 75) { continue }
  if (-not $first) { [void]$zb.Append(',') }; $first = $false; $zipCount++
  [void]$zb.Append('"' + $zCode[$i] + '":[' + $nIdx[$i] + ',' + [int][Math]::Round($nDist[$i]) + ']')
}
[void]$zb.Append('}')
[IO.File]::WriteAllText((Join-Path $OutDir 'zip_index.json'), $zb.ToString(), $utf8)
Copy-Item (Join-Path $repo 'data/states.json') (Join-Path $OutDir 'states.json') -Force
Copy-Item (Join-Path $repo 'data/places.json') (Join-Path $OutDir 'places.json') -Force   # city list for the map's search
Copy-Item (Join-Path $repo 'data/articles.json') (Join-Path $OutDir 'articles.json') -Force   # Journal articles shown under the map

$tpl = [IO.File]::ReadAllText((Join-Path $repo 'template/map.html'))
$embedSrc = if ($PagesUrl) { $PagesUrl.TrimEnd('/') + '/' } else { 'https://YOUR-ACCOUNT.github.io/atmos-map/' }
$embed = $tpl.Replace('<!--__INLINE_DATA__-->', '').Replace('data-src=""', "data-src=`"$embedSrc`"")
[IO.File]::WriteAllText((Join-Path $OutDir 'embed.html'), $embed, $utf8)
$preview = $tpl.Replace('<!--__INLINE_DATA__-->', '').Replace('data-src=""', 'data-src="./"')
$page = "<!doctype html>`n<html lang=`"en`"><head><meta charset=`"utf-8`"><meta name=`"viewport`" content=`"width=device-width, initial-scale=1`"><title>Air quality, wildfire smoke and UV map</title>" +
  "<style>body{margin:0;padding:24px 16px;font-family:system-ui,-apple-system,Segoe UI,Roboto,sans-serif;background:#fafafa}</style></head><body>`n$preview`n</body></html>"
[IO.File]::WriteAllText((Join-Path $OutDir 'index.html'), $page, $utf8)
Write-Host ("Done: {0} cities, {1} fires, {2} smoke areas, {3} ZIP codes -> {4}" -f $list.Count, $pf.Count, $smoke.Count, $zipCount, $OutDir)
