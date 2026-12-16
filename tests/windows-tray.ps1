$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
. (Join-Path $root 'windows/TrayCore.ps1')

function Assert-Test([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

# Exercise the shared transaction without touching the machine's DNS.
function Get-NetAdapter { [pscustomobject]@{ InterfaceType=6; Status='Up'; ifIndex=9; Name='Test' } }
function Get-DnsBackup { 'backup' }
function Set-DnsClientServerAddress { $script:reset = $true }
function Clear-DnsClientCache { }
function Get-DnsClientServerAddress { }
function Get-DnsClientDohServerAddress { }
function Test-ConnectionAfterSwitch { if ($script:failCheck) { throw 'Simulated connection failure' } }
function Restore-DnsBackup { param($backup,$dohBackup); if ($backup[0] -ne 'backup') { throw 'Wrong backup' }; $script:restored = $true }
$script:reset = $false
$script:restored = $false
$script:failCheck = $false
Invoke-DnsSelection '1' ([ordered]@{})
if (-not $reset -or $restored) { throw 'Automatic DNS success path failed' }
$script:failCheck = $true
$thrown = $false
try { Invoke-DnsSelection '1' ([ordered]@{}) } catch { $thrown = $true }
if (-not $thrown -or -not $restored) { throw 'Failure must restore DNS and reach the tray helper' }
Write-Output 'PASS shared automatic DNS transaction and rollback/error propagation'

$testList = Join-Path ([IO.Path]::GetTempPath()) ('dns-tray-' + [guid]::NewGuid() + '/dns-user.txt')
try {
    $names = @(& (Join-Path $root 'windows/TrayBackend.ps1') -Action list -ListPath $testList)
    if ($names.Count -ne 8) { throw 'Backend did not return all defaults' }
    foreach ($name in $names) { [void][Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($name)) }
    Write-Output 'PASS tray backend defaults and encoded profile names'
} finally {
    if (Test-Path -LiteralPath $testList) { Remove-Item -LiteralPath $testList }
    $testDirectory = Split-Path $testList -Parent
    if (Test-Path -LiteralPath $testDirectory) { Remove-Item -LiteralPath $testDirectory }
}

$profiles = @(Read-DnsListFile (Join-Path $root 'lists/dns-defaults.txt'))
$script:testAdapters = @([pscustomobject]@{ InterfaceType=6; Status='Up'; ifIndex=9 })
$script:testManual = ''
$script:testV4 = @('192.168.1.1')
$script:testV6 = @()
function Get-NetAdapter { $script:testAdapters }
function Get-DnsBackup { param($adapters); [pscustomobject]@{Manual=$script:testManual} }
function Get-DnsClientServerAddress {
    param($InterfaceIndex,$AddressFamily)
    $addresses = if ($AddressFamily -eq 'IPv4') { $script:testV4 } else { $script:testV6 }
    [pscustomobject]@{ServerAddresses=@($addresses)}
}
if ((Get-ActiveDnsName $profiles) -ne '#auto') { throw 'DHCP DNS must be automatic, regardless of router address' }
$script:testManual = '217.144.190.216,109.120.187.249'
$script:testV4 = @('217.144.190.216','109.120.187.249')
if ((Get-ActiveDnsName $profiles) -ne 'MagicDNS') { throw 'Active MagicDNS profile not detected' }
$script:testV6 = @('2001:db8::1')
if ((Get-ActiveDnsName $profiles) -ne '#other') { throw 'Unexpected IPv6 must not claim profile is active' }
$script:testV4 = @($profiles[1].V4)
$script:testV6 = @($profiles[1].V6 | ForEach-Object { ([Net.IPAddress]::Parse($_)).ToString() })
if ((Get-ActiveDnsName $profiles) -ne 'DNS-AI') { throw 'Equivalent IPv6 notation must match' }
$script:testAdapters = @()
if ((Get-ActiveDnsName $profiles) -ne '#offline') { throw 'Offline detection failed' }
$script:testAdapters = @([pscustomobject]@{ InterfaceType=6; Status='Up'; ifIndex=9 },[pscustomobject]@{ InterfaceType=71; Status='Up'; ifIndex=10 })
function Get-DnsBackup { param($adapters); [pscustomobject]@{Manual=$(if($adapters[0].ifIndex -eq 9){''}else{'1.1.1.1'})} }
if ((Get-ActiveDnsName $profiles) -ne '#mixed') { throw 'Different adapter DNS must not display a shared checkmark' }
Write-Output 'PASS active profile, DHCP, IPv6 mismatch/normalization, offline and mixed adapters'

# DNS ping aggregation and formatting use substituted probe results, without network I/O.
[byte[]]$goodDnsBody = @(0x12,0x34,0x81,0x80,0,1,0,1,0,0,0,0,7,101,120,97,109,112,108,101,3,99,111,109,0,0,1,0,1,0xc0,0x0c,0,1,0,1,0,0,0,60,0,4,93,184,216,34)
function New-PingResult([string]$Address, [int]$Latency, $ErrorCode = $null, [byte[]]$Body = $null) {
    if ($null -eq $Body) { $Body = $goodDnsBody }
    $resolvedBody = $Body
    if ($null -ne $ErrorCode) { $resolvedBody = $null }
    [pscustomobject]@{ Ok=($null -eq $ErrorCode); LatencyMs=$Latency; Body=$resolvedBody; Error=$ErrorCode; Endpoint='https://dns.example/query'; Address=$Address }
}
$pingProfiles = @(
    [pscustomobject]@{ Key='2'; Name='MagicDNS'; V4=@('192.0.2.1','192.0.2.2'); V6=@(); Doh='https://dns.example/query' },
    [pscustomobject]@{ Key='3'; Name='GeoHide (Россия)'; V4=@('192.0.2.3','192.0.2.4'); V6=@(); Doh='https://dns2.example/query' },
    [pscustomobject]@{ Key='4'; Name='Мой DNS'; V4=@('192.0.2.5','192.0.2.6'); V6=@(); Doh='https://custom.example/query' }
)
$pingResults = @(
    (New-PingResult '192.0.2.1' 55),
    (New-PingResult '192.0.2.2' 38),
    (New-PingResult '192.0.2.3' 0 'timeout'),
    (New-PingResult '192.0.2.4' 12 $null ([byte[]]@(1,2,3))),
    (New-PingResult '192.0.2.5' 91),
    (New-PingResult '192.0.2.6' 0 'network')
)
$summaries = @(ConvertTo-DohPingProfileSummaries $pingProfiles $pingResults)
Assert-Test ($summaries.Count -eq 3) 'Ping profile count'
Assert-Test ($summaries[0].Ok -and $summaries[0].LatencyMs -eq 38) 'Minimum latency from multiple addresses'
Assert-Test ($summaries[0].Detail -ceq "192.0.2.1: 55 мс`n192.0.2.2: 38 мс") 'Successful address detail order'
Assert-Test (-not $summaries[1].Ok -and $null -eq $summaries[1].LatencyMs) 'Full failure availability'
Assert-Test ($summaries[1].Detail -ceq "192.0.2.3: таймаут`n192.0.2.4: неверный ответ DoH") 'Full failure reasons'
Assert-Test ($summaries[2].Ok -and $summaries[2].LatencyMs -eq 91 -and $summaries[2].Name -ceq 'Мой DNS') 'Custom profile aggregation'
Assert-Test ($summaries[2].Detail -ceq "192.0.2.5: 91 мс`n192.0.2.6: TLS/сеть") 'Partial failure reasons'
$partial = Get-DohPingProfileSummary 'Partial' @((New-PingResult '192.0.2.7' 0 'timeout'), (New-PingResult '192.0.2.8' 42))
Assert-Test ($partial.Ok -and $partial.LatencyMs -eq 42 -and $partial.Detail -ceq "192.0.2.7: таймаут`n192.0.2.8: 42 мс") 'Partial failure minimum latency'
$failed = Get-DohPingProfileSummary 'Failed' @((New-PingResult '192.0.2.9' 0 'HTTP 503'), (New-PingResult '192.0.2.10' 0 'timeout'))
Assert-Test (-not $failed.Ok -and $null -eq $failed.LatencyMs -and $failed.Detail -ceq "192.0.2.9: HTTP 503`n192.0.2.10: таймаут") 'HTTP failure formatting'
Assert-Test ((Get-DohPingSuffix $summaries[0]) -ceq ' · 38 мс') 'Success suffix'
Assert-Test ((Get-DohPingTitle 'MagicDNS' $summaries[0]) -ceq 'MagicDNS · 38 мс') 'Success title'
Assert-Test ((Get-DohPingSuffix $summaries[1]) -ceq ' · нет ответа') 'Failure suffix'
Assert-Test ((Get-DohPingTooltip $summaries[1]) -ceq "192.0.2.3: таймаут`n192.0.2.4: неверный ответ DoH") 'Tooltip detail'
$line = Format-DohPingLine $summaries[1]
$parsed = ConvertFrom-DohPingLine $line
Assert-Test (-not $parsed.Ok -and $null -eq $parsed.LatencyMs -and $parsed.Name -ceq 'GeoHide (Россия)' -and $parsed.Detail -ceq $summaries[1].Detail) 'Backend line format/parse'
$customLine = Format-DohPingLine $summaries[2]
$customParsed = ConvertFrom-DohPingLine $customLine
Assert-Test ($customParsed.Ok -and $customParsed.LatencyMs -eq 91 -and $customParsed.Name -ceq 'Мой DNS') 'Cyrillic line round-trip'
$invalidLine = $false
try { ConvertFrom-DohPingLine 'broken' | Out-Null } catch { $invalidLine = $true }
Assert-Test $invalidLine 'Malformed ping line was accepted'
Write-Output 'PASS DNS ping aggregation, minimum latency, partial/full failure, lines, suffixes and tooltip'

if (-not ('DohProbe' -as [type])) { Add-Type -Path (Join-Path $root 'windows/DohProbe.cs') }
$dohProbeType = 'DohProbe' -as [type]
Assert-Test ($null -ne $dohProbeType -and $null -ne $dohProbeType.GetMethod('Probe') -and $null -ne $dohProbeType.GetMethod('ProbeMany') -and $null -ne $dohProbeType.GetMethod('Query')) 'DohProbe API missing'
Write-Output 'PASS DohProbe.cs compiles without new references and exposes Probe, ProbeMany and Query'

$emptyPingList = Join-Path ([IO.Path]::GetTempPath()) ('dns-tray-ping-' + [guid]::NewGuid() + '/dns-user.txt')
try {
    [void][IO.Directory]::CreateDirectory((Split-Path $emptyPingList -Parent))
    [IO.File]::WriteAllText($emptyPingList, '', [Text.UTF8Encoding]::new($false))
    $emptyPingOutput = & (Join-Path $root 'windows/TrayBackend.ps1') -Action ping -ListPath $emptyPingList
    Assert-Test (([string]::Join('', @($emptyPingOutput))).Length -eq 0) 'Backend ping on empty list produced unexpected output'
    Write-Output 'PASS tray backend ping action accepts an empty list without network requests'
} finally {
    $emptyPingDirectory = Split-Path $emptyPingList -Parent
    if (Test-Path -LiteralPath $emptyPingDirectory) { Remove-Item -LiteralPath $emptyPingDirectory -Recurse -Force }
}
