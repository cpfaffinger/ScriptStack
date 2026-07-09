<#
.SYNOPSIS
    Verwaltet Hetzner Cloud Server (Deploy + Lifecycle) mit unserem cloud-init Script.

.DESCRIPTION
    Multi-Action-Tool fuer Hetzner Cloud. Liest config.json (apiToken etc.)
    aus dem Script-Verzeichnis.

    Aktionen (via -Action, Pflichtangabe - kein Default):
      deploy    Erstellt einen neuen Server gemaess config.json,
                loest Location/Server-Type/Image dynamisch auf, wartet auf
                die Boot-Action und gibt die Zugangsdaten aus.
      list      Listet alle Server im Projekt mit ID, Name, Status, Typ,
                Location und IPv4. Die ID wird fuer alle weiteren Aktionen
                via -ServerId benoetigt.
      start     Schaltet den Server ein (poweron).
      shutdown  Faehrt den Server sauber herunter (ACPI shutdown).
      poweroff  Hartes Ausschalten / Power down (poweroff).
      reboot    Sauberer Neustart (ACPI reboot).
      reset     Harter Neustart (reset).
      delete    Loescht den Server unwiderruflich (Bestaetigung noetig, ausser -Force).

.PARAMETER Action
    Auszufuehrende Aktion. Pflichtangabe - ohne -Action wird nichts ausgefuehrt
    (insbesondere KEIN deploy), stattdessen erscheint die Hilfe.

.PARAMETER ServerId
    Hetzner Server-ID (Pflicht fuer start/shutdown/poweroff/reboot/reset/delete).
    IDs via '-Action list' ermitteln. Alias: -Id.

.PARAMETER Force
    Ueberspringt Sicherheitsabfragen (aktuell: delete).

.EXAMPLE
    .\Manage-HetznerServer.ps1 -Action deploy
    Deployt einen neuen Server gemaess config.json.

.EXAMPLE
    .\Manage-HetznerServer.ps1 -Action list

.EXAMPLE
    .\Manage-HetznerServer.ps1 -Action shutdown -ServerId 12345678

.EXAMPLE
    .\Manage-HetznerServer.ps1 -Action delete -ServerId 12345678 -Force

.NOTES
    PowerShell 5.1 kompatibel (keine PS 7+ Operatoren).
    UTF-8 Body-Encoding fuer cloud-init Payload.
    Hetzner kennt kein "pause"/Suspend - das naechstliegende ist 'poweroff'.
#>

[CmdletBinding()]
param(
    [ValidateSet('deploy','list','start','shutdown','poweroff','reboot','reset','delete')]
    [string]$Action,

    [Alias('Id')]
    [long]$ServerId = 0,

    [switch]$Force,

    [string]$ConfigPath    = (Join-Path $PSScriptRoot 'config.json'),
    [string]$CloudInitPath = $null  # Wird ggf. aus config.cloudInitFile abgeleitet
)

# --- Strict Mode & Konsole ---
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'

# UTF-8 fuer Konsolen-Output (sonst broken Umlaute in Logs/Mails)
[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false

# TLS 1.2 erzwingen (PS 5.1 Default ist sonst manchmal TLS 1.0)
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# ============================================================
# Hilfsfunktionen
# ============================================================

function Write-Info  { param([string]$Msg) Write-Host "[INFO]  $Msg" -ForegroundColor Cyan }
function Write-Ok    { param([string]$Msg) Write-Host "[OK]    $Msg" -ForegroundColor Green }
function Write-Warn2 { param([string]$Msg) Write-Host "[WARN]  $Msg" -ForegroundColor Yellow }
function Write-Err2  { param([string]$Msg) Write-Host "[ERROR] $Msg" -ForegroundColor Red }

function New-RandomToken {
    <#
        Erzeugt einen zufaelligen, kleingeschriebenen alphanumerischen String.
        Wird fuer den %RANDOM%-Platzhalter im serverName genutzt.
        Zeichensatz bleibt RFC-1123-konform (a-z, 0-9) -> gueltiger Hostname.
    #>
    param([int] $Length = 12)

    $alphabet = '0123456789abcdefghijklmnopqrstuvwxyz'
    $sb = New-Object System.Text.StringBuilder
    for ($i = 0; $i -lt $Length; $i++) {
        $idx = Get-Random -Minimum 0 -Maximum $alphabet.Length
        [void]$sb.Append($alphabet[$idx])
    }
    return $sb.ToString()
}

function Resolve-ServerName {
    <#
        Ersetzt im serverName den Platzhalter %RANDOM% durch einen
        Zufallsstring. Optional kann eine Laenge via %RANDOM:N% angegeben
        werden (z.B. %RANDOM:6%). Mehrere Vorkommen werden jeweils einzeln
        mit unterschiedlichen Strings ersetzt.
    #>
    param([Parameter(Mandatory)] [string] $Name)

    # %RANDOM:N% (mit expliziter Laenge)
    $resolved = [regex]::Replace($Name, '%RANDOM:(\d+)%', {
        param($m)
        New-RandomToken -Length ([int]$m.Groups[1].Value)
    })
    # %RANDOM% (Default-Laenge)
    $resolved = [regex]::Replace($resolved, '%RANDOM%', {
        param($m)
        New-RandomToken
    })
    return $resolved
}

function Invoke-HetznerApi {
    <#
        Wrapper um Invoke-RestMethod mit:
        - Bearer-Token Header
        - UTF-8 JSON Body (kritisch fuer cloud-init Umlaute, falls vorhanden)
        - Konsolidiertem Error-Handling (zeigt Hetzners Fehlermeldung)
    #>
    param(
        [Parameter(Mandatory)] [string] $Method,
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $Token,
        [object] $Body = $null
    )

    $uri = "https://api.hetzner.cloud/v1$Path"
    $headers = @{
        'Authorization' = "Bearer $Token"
        'Accept'        = 'application/json'
    }

    $params = @{
        Method  = $Method
        Uri     = $uri
        Headers = $headers
    }

    if ($null -ne $Body) {
        $json = $Body | ConvertTo-Json -Depth 20 -Compress
        # WICHTIG: explizit als UTF-8 Bytes senden, sonst Default-ANSI
        $params['Body']        = [System.Text.Encoding]::UTF8.GetBytes($json)
        $params['ContentType'] = 'application/json; charset=utf-8'
    }

    try {
        return Invoke-RestMethod @params
    }
    catch {
        $errMsg = $_.Exception.Message
        # Versuche den JSON-Error-Body aus der Response zu extrahieren
        try {
            $resp = $_.Exception.Response
            if ($resp) {
                $stream = $resp.GetResponseStream()
                $reader = New-Object System.IO.StreamReader($stream)
                $errBody = $reader.ReadToEnd()
                if ($errBody) {
                    $errMsg = "$errMsg`n  Response: $errBody"
                }
            }
        } catch { }
        throw "Hetzner API $Method $Path fehlgeschlagen: $errMsg"
    }
}

function Get-AllPaged {
    <#
        Hetzner paginiert mit ?page=N&per_page=50. Diese Funktion sammelt
        alle Seiten und gibt einen flachen Array zurueck.
    #>
    param(
        [Parameter(Mandatory)] [string] $Token,
        [Parameter(Mandatory)] [string] $Path,         # z.B. '/locations'
        [Parameter(Mandatory)] [string] $RootProperty  # z.B. 'locations'
    )

    $all = @()
    $page = 1
    do {
        $sep = if ($Path -match '\?') { '&' } else { '?' }
        $result = Invoke-HetznerApi -Method GET -Token $Token `
                                    -Path "$Path${sep}page=$page&per_page=50"
        $all += $result.$RootProperty
        $next = $null
        if ($result.PSObject.Properties.Name -contains 'meta' -and `
            $result.meta.PSObject.Properties.Name -contains 'pagination') {
            $next = $result.meta.pagination.next_page
        }
        $page = $next
    } while ($null -ne $page)

    return ,$all  # Komma erzwingt Array-Rueckgabe auch bei 1 Element
}

function Resolve-Location {
    param([Parameter(Mandatory)] [string] $Token,
          [Parameter(Mandatory)] [string] $Name)

    Write-Info "Locations werden geladen..."
    $locs = Get-AllPaged -Token $Token -Path '/locations' -RootProperty 'locations'
    $match = $locs | Where-Object { $_.name -eq $Name }
    if (-not $match) {
        $avail = ($locs | ForEach-Object { "$($_.name) ($($_.city))" }) -join ', '
        throw "Location '$Name' nicht gefunden. Verfuegbar: $avail"
    }
    Write-Ok "Location: $($match.name) - $($match.city), $($match.country)"
    return $match
}

function Resolve-ServerType {
    param([Parameter(Mandatory)] [string] $Token,
          [Parameter(Mandatory)] [string] $Name,
          [Parameter(Mandatory)] [string] $LocationName)

    Write-Info "Server-Types werden geladen..."
    $types = Get-AllPaged -Token $Token -Path '/server_types' -RootProperty 'server_types'
    $match = $types | Where-Object { $_.name -eq $Name }
    if (-not $match) {
        $avail = ($types | Where-Object { -not $_.deprecated } |
                  Sort-Object name | ForEach-Object { $_.name }) -join ', '
        throw "Server-Type '$Name' nicht gefunden. Verfuegbar: $avail"
    }
    if ($match.deprecated) {
        Write-Warn2 "Server-Type '$Name' ist als deprecated markiert."
    }

    # Verfuegbarkeit am Ziel-Standort pruefen (Preise-Array enthaelt nur unterstuetzte Locations)
    $priceAtLoc = $match.prices | Where-Object { $_.location -eq $LocationName }
    if (-not $priceAtLoc) {
        $where = ($match.prices | ForEach-Object { $_.location }) -join ', '
        throw "Server-Type '$Name' ist in Location '$LocationName' nicht verfuegbar. Verfuegbar in: $where"
    }

    $monthlyGross = [decimal]$priceAtLoc.price_monthly.gross
    Write-Ok ("Server-Type: {0} ({1} vCPU, {2} GB RAM, {3} GB Disk) - {4:N2} EUR/Monat in {5}" -f `
              $match.name, $match.cores, $match.memory, $match.disk, $monthlyGross, $LocationName)
    return $match
}

function Resolve-Image {
    param([Parameter(Mandatory)] [string] $Token,
          [Parameter(Mandatory)] [string] $Name,
          [Parameter(Mandatory)] [string] $Architecture)

    Write-Info "Images werden geladen (type=system, architecture=$Architecture)..."
    # Filter direkt in der URL fuer weniger Pagination-Overhead
    $imgs = Get-AllPaged -Token $Token `
            -Path "/images?type=system&architecture=$Architecture" `
            -RootProperty 'images'
    $match = $imgs | Where-Object { $_.name -eq $Name }
    if (-not $match) {
        $avail = ($imgs | Sort-Object name | ForEach-Object { $_.name }) -join ', '
        throw "Image '$Name' (architecture=$Architecture) nicht gefunden. Verfuegbar: $avail"
    }
    if ($match.deprecated) {
        Write-Warn2 "Image '$Name' ist als deprecated markiert (Deprecation-Date: $($match.deprecated))."
    }
    Write-Ok "Image: $($match.name) ($($match.description), $($match.os_flavor) $($match.os_version))"
    return $match
}

function Wait-ForAction {
    param([Parameter(Mandatory)] [string] $Token,
          [Parameter(Mandatory)] [long]   $ActionId,
          [int] $TimeoutSeconds = 300,
          [int] $PollSeconds    = 3)

    Write-Info "Warte auf Action $ActionId (max ${TimeoutSeconds}s)..."
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        Start-Sleep -Seconds $PollSeconds
        $result = Invoke-HetznerApi -Method GET -Token $Token -Path "/actions/$ActionId"
        $a = $result.action
        Write-Host ("  Status: {0,-10} Progress: {1}%" -f $a.status, $a.progress)
        if ($a.status -eq 'success') {
            Write-Ok "Action $ActionId erfolgreich abgeschlossen."
            return $a
        }
        if ($a.status -eq 'error') {
            $code = if ($a.error) { $a.error.code }    else { 'unknown' }
            $msg  = if ($a.error) { $a.error.message } else { 'no details' }
            throw "Action $ActionId fehlgeschlagen: [$code] $msg"
        }
    } while ((Get-Date) -lt $deadline)

    throw "Action $ActionId hat Timeout nach ${TimeoutSeconds}s erreicht."
}

function Get-ServerIpv4 {
    # Liefert die IPv4 eines Server-Objekts oder '-' (StrictMode-sicher)
    param([Parameter(Mandatory)] [object] $Server)
    if ($Server.public_net.ipv4 -and $Server.public_net.ipv4.ip) {
        return $Server.public_net.ipv4.ip
    }
    return '-'
}

function Get-ServerById {
    <#
        Holt einen einzelnen Server per ID. Wirft eine verstaendliche
        Meldung statt eines rohen 404, wenn die ID nicht existiert.
    #>
    param([Parameter(Mandatory)] [string] $Token,
          [Parameter(Mandatory)] [long]   $Id)

    try {
        $detail = Invoke-HetznerApi -Method GET -Token $Token -Path "/servers/$Id"
        return $detail.server
    }
    catch {
        throw "Server mit ID $Id nicht gefunden (oder API-Fehler). '-Action list' zeigt gueltige IDs.`n$($_.Exception.Message)"
    }
}

function Invoke-ListServers {
    <#
        Listet alle Server im Projekt als Tabelle. Die ID-Spalte ist der
        Wert, den man fuer -ServerId bei start/shutdown/.../delete braucht.
    #>
    param([Parameter(Mandatory)] [string] $Token)

    Write-Info "Server werden geladen..."
    $servers = Get-AllPaged -Token $Token -Path '/servers' -RootProperty 'servers'

    if (-not $servers -or $servers.Count -eq 0) {
        Write-Warn2 "Keine Server im Projekt gefunden."
        return
    }

    # Cache einmal lesen, um DNS-Namen je Server zuzuordnen.
    $cache = Read-ServerCache

    $rows = foreach ($s in $servers) {
        $dns   = '-'
        $entry = $cache.servers | Where-Object { $_.id -eq $s.id } | Select-Object -First 1
        $eCf   = Get-CacheCloudflare -Entry $entry
        if ($eCf -and $eCf.dnsName) { $dns = $eCf.dnsName }

        [PSCustomObject]@{
            ID       = $s.id
            Name     = $s.name
            Status   = $s.status
            Type     = $s.server_type.name
            Location = $s.datacenter.location.name
            IPv4     = (Get-ServerIpv4 -Server $s)
            DNS      = $dns
        }
    }

    $rows | Sort-Object Name | Format-Table -AutoSize | Out-Host
    Write-Ok "$($servers.Count) Server gefunden. ID fuer -ServerId bei start/shutdown/poweroff/reboot/reset/delete verwenden."
}

function Invoke-ServerPowerAction {
    <#
        Fuehrt eine Power-Action gegen /servers/{id}/actions/{apiAction} aus.
        ApiAction: poweron | shutdown | poweroff | reboot | reset
    #>
    param([Parameter(Mandatory)] [string] $Token,
          [Parameter(Mandatory)] [long]   $Id,
          [Parameter(Mandatory)] [string] $ApiAction,
          [switch] $Wait)

    $srv = Get-ServerById -Token $Token -Id $Id
    Write-Info "Server '$($srv.name)' (ID $Id, aktuell: $($srv.status)) -> $ApiAction"

    $resp = Invoke-HetznerApi -Method POST -Token $Token -Path "/servers/$Id/actions/$ApiAction"

    if ($Wait -and $resp.action -and $resp.action.id) {
        Wait-ForAction -Token $Token -ActionId $resp.action.id
    }

    Start-Sleep -Seconds 1
    $after = Get-ServerById -Token $Token -Id $Id
    Write-Ok "Fertig. Neuer Status: $($after.status)"
}

function Remove-ServerById {
    <#
        Loescht einen Server unwiderruflich. DELETE liefert eine Action,
        auf die optional gewartet wird.
    #>
    param([Parameter(Mandatory)] [string] $Token,
          [Parameter(Mandatory)] [long]   $Id,
          [switch] $Wait)

    $srv = Get-ServerById -Token $Token -Id $Id
    Write-Info "Loesche Server '$($srv.name)' (ID $Id, IPv4 $(Get-ServerIpv4 -Server $srv))..."

    $resp = Invoke-HetznerApi -Method DELETE -Token $Token -Path "/servers/$Id"

    if ($Wait -and $resp -and ($resp.PSObject.Properties.Name -contains 'action') -and `
        $resp.action -and $resp.action.id) {
        Wait-ForAction -Token $Token -ActionId $resp.action.id
    }
    Write-Ok "Server $Id geloescht."
}

function Confirm-Or-Exit {
    <#
        Sicherheitsabfrage. Mit -Force wird sie uebersprungen.
        Bei Ablehnung beendet das Script mit Exit-Code 0.
    #>
    param([Parameter(Mandatory)] [string] $Message,
          [switch] $Force)

    if ($Force) { return }
    $ans = Read-Host "$Message Fortfahren? [y/N]"
    if ($ans -notmatch '^(y|yes|j|ja)$') {
        Write-Warn2 "Abgebrochen."
        exit 0
    }
}

# ------------------------------------------------------------
# Cloudflare DNS
# ------------------------------------------------------------

function Invoke-CloudflareApi {
    <#
        Wrapper um die Cloudflare API v4 (Bearer = scoped API-Token).
        Gibt das deserialisierte JSON zurueck und zeigt bei Fehlern die
        Cloudflare-Fehlermeldung (errors[].message).
    #>
    param(
        [Parameter(Mandatory)] [string] $Method,
        [Parameter(Mandatory)] [string] $Path,    # z.B. '/zones'
        [Parameter(Mandatory)] [string] $Token,
        [object] $Body = $null
    )

    $uri = "https://api.cloudflare.com/client/v4$Path"
    $headers = @{
        'Authorization' = "Bearer $Token"
        'Accept'        = 'application/json'
    }
    $params = @{ Method = $Method; Uri = $uri; Headers = $headers }

    if ($null -ne $Body) {
        $json = $Body | ConvertTo-Json -Depth 20 -Compress
        $params['Body']        = [System.Text.Encoding]::UTF8.GetBytes($json)
        $params['ContentType'] = 'application/json; charset=utf-8'
    }

    try {
        return Invoke-RestMethod @params
    }
    catch {
        $errMsg = $_.Exception.Message
        try {
            $resp = $_.Exception.Response
            if ($resp) {
                $reader  = New-Object System.IO.StreamReader($resp.GetResponseStream())
                $errBody = $reader.ReadToEnd()
                if ($errBody) { $errMsg = "$errMsg`n  Response: $errBody" }
            }
        } catch { }
        throw "Cloudflare API $Method $Path fehlgeschlagen: $errMsg"
    }
}

function Get-CloudflareConfig {
    <#
        Liest den optionalen 'cloudflare'-Block aus der Config und liefert
        ein normalisiertes Objekt zurueck. Enabled ist nur dann $true, wenn
        enable=true UND Token UND dnsName gesetzt (nicht Platzhalter) sind.
        %SERVERNAME% im dnsName wird durch den aufgeloesten Server-Namen ersetzt.
    #>
    param([Parameter(Mandatory)] [object] $Config,
          [Parameter(Mandatory)] [string] $ServerName)

    $cf = [PSCustomObject]@{ Enabled = $false; Token = $null; AccountId = $null; DnsName = $null; Ttl = 1 }
    if (-not ($Config.PSObject.Properties.Name -contains 'cloudflare')) { return $cf }

    $c = $Config.cloudflare
    $enable = $false
    if ($c.PSObject.Properties.Name -contains 'enable')    { $enable = [bool]$c.enable }
    $token  = $null
    if ($c.PSObject.Properties.Name -contains 'apiToken')  { $token  = [string]$c.apiToken }
    $acct   = $null
    if ($c.PSObject.Properties.Name -contains 'accountId') { $acct   = [string]$c.accountId }
    $dns    = $null
    if ($c.PSObject.Properties.Name -contains 'dnsName')   { $dns    = [string]$c.dnsName }
    if ($c.PSObject.Properties.Name -contains 'ttl' -and $c.ttl) { $cf.Ttl = [int]$c.ttl }

    if ($dns) { $dns = $dns.Replace('%SERVERNAME%', $ServerName) }

    # Account-ID ist optional (Filter bei der Zonensuche). Platzhalter -> leer.
    if ([string]::IsNullOrWhiteSpace($acct) -or $acct -eq 'YOUR_CLOUDFLARE_ACCOUNT_ID') { $acct = $null }

    $tokenOk = (-not [string]::IsNullOrWhiteSpace($token)) -and ($token -ne 'YOUR_CLOUDFLARE_API_TOKEN')
    $dnsOk   = (-not [string]::IsNullOrWhiteSpace($dns))

    $cf.Token     = $token
    $cf.AccountId = $acct
    $cf.DnsName   = $dns
    $cf.Enabled   = ($enable -and $tokenOk -and $dnsOk)
    return $cf
}

function Get-CloudflareZone {
    <#
        Findet die zum DNS-Namen passende Zone (laengstes Suffix-Match).
        Beispiel: 'a.b.example.com' -> Zone 'example.com'.
        AccountId ist optional und filtert die Zonenliste (GET /zones?account.id=...).
    #>
    param([Parameter(Mandatory)] [string] $Token,
          [Parameter(Mandatory)] [string] $DnsName,
          [string] $AccountId)

    $path = '/zones?per_page=50'
    if (-not [string]::IsNullOrWhiteSpace($AccountId)) {
        $path += "&account.id=$AccountId"
    }
    $resp = Invoke-CloudflareApi -Method GET -Token $Token -Path $path
    $zones = $resp.result

    $best = $null
    foreach ($z in $zones) {
        if ($DnsName -eq $z.name -or $DnsName.EndsWith(".$($z.name)")) {
            if ($null -eq $best -or $z.name.Length -gt $best.name.Length) { $best = $z }
        }
    }
    if ($null -eq $best) {
        throw "Keine Cloudflare-Zone passt zu '$DnsName'. Hat der API-Token Zugriff auf die zugehoerige Zone (Permission Zone.DNS:Edit)?"
    }
    return $best
}

function Set-CloudflareDnsRecord {
    <#
        Legt einen non-proxied A-Record an bzw. aktualisiert ihn, falls er
        schon existiert (idempotent fuer Re-Deploys). Liefert ein Objekt mit
        Status ('angelegt'/'aktualisiert') und RecordId zurueck.
    #>
    param([Parameter(Mandatory)] [string] $Token,
          [Parameter(Mandatory)] [string] $ZoneId,
          [Parameter(Mandatory)] [string] $Name,
          [Parameter(Mandatory)] [string] $Ip,
          [int] $Ttl = 1)

    $body = @{
        type    = 'A'
        name    = $Name
        content = $Ip
        ttl     = $Ttl
        proxied = $false   # explizit non-proxied (DNS only)
    }

    $existing = Invoke-CloudflareApi -Method GET -Token $Token `
                    -Path "/zones/$ZoneId/dns_records?type=A&name=$Name"

    if ($existing.result -and $existing.result.Count -gt 0) {
        $recId = $existing.result[0].id
        Invoke-CloudflareApi -Method PUT -Token $Token `
            -Path "/zones/$ZoneId/dns_records/$recId" -Body $body | Out-Null
        return [PSCustomObject]@{ Status = 'aktualisiert'; RecordId = $recId }
    }
    else {
        $resp = Invoke-CloudflareApi -Method POST -Token $Token `
            -Path "/zones/$ZoneId/dns_records" -Body $body
        return [PSCustomObject]@{ Status = 'angelegt'; RecordId = $resp.result.id }
    }
}

function Remove-CloudflareDnsRecord {
    <#
        Loescht einen DNS-Record per Zone-/Record-ID. 404 (Record schon weg)
        wird als Erfolg behandelt.
    #>
    param([Parameter(Mandatory)] [string] $Token,
          [Parameter(Mandatory)] [string] $ZoneId,
          [Parameter(Mandatory)] [string] $RecordId)

    try {
        Invoke-CloudflareApi -Method DELETE -Token $Token `
            -Path "/zones/$ZoneId/dns_records/$RecordId" | Out-Null
    }
    catch {
        if ($_.Exception.Message -match '\b404\b|Not Found|81044') {
            return  # Record existiert nicht mehr -> ok
        }
        throw
    }
}

# ------------------------------------------------------------
# Lokaler Server-Cache (servers-cache.json neben dem Script)
# Speichert KEINE Secrets - nur ID, Name, IP, Cloudflare Zone/Record-ID,
# damit beim delete der passende DNS-Record gefunden werden kann.
# ------------------------------------------------------------

function Get-CachePath { return (Join-Path $PSScriptRoot 'servers-cache.json') }

function Read-ServerCache {
    $path = Get-CachePath
    if (-not (Test-Path $path)) { return [PSCustomObject]@{ servers = @() } }
    try {
        $raw = Get-Content -Path $path -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { return [PSCustomObject]@{ servers = @() } }
        $obj = $raw | ConvertFrom-Json
        if (-not ($obj.PSObject.Properties.Name -contains 'servers') -or $null -eq $obj.servers) {
            return [PSCustomObject]@{ servers = @() }
        }
        # servers immer als Array normalisieren (ConvertFrom-Json liefert bei 1 Element ggf. ein Skalar)
        $obj.servers = @($obj.servers)
        return $obj
    }
    catch {
        Write-Warn2 "Server-Cache nicht lesbar ($($_.Exception.Message)) - nutze leeren Cache."
        return [PSCustomObject]@{ servers = @() }
    }
}

function Write-ServerCache {
    param([Parameter(Mandatory)] [object] $Cache)
    $path = Get-CachePath
    $json = ($Cache | ConvertTo-Json -Depth 20)
    $utf8NoBom = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($path, $json, $utf8NoBom)
}

function Set-ServerCacheEntry {
    # Fuegt einen Eintrag hinzu bzw. ersetzt den vorhandenen mit gleicher id.
    param([Parameter(Mandatory)] [object] $Entry)
    $cache = Read-ServerCache
    $list  = @($cache.servers | Where-Object { $_.id -ne $Entry.id })
    $list += $Entry
    $cache.servers = $list
    Write-ServerCache -Cache $cache
}

function Get-ServerCacheEntry {
    param([Parameter(Mandatory)] [long] $Id)
    $cache = Read-ServerCache
    return ($cache.servers | Where-Object { $_.id -eq $Id } | Select-Object -First 1)
}

function Remove-ServerCacheEntry {
    param([Parameter(Mandatory)] [long] $Id)
    $cache = Read-ServerCache
    $cache.servers = @($cache.servers | Where-Object { $_.id -ne $Id })
    Write-ServerCache -Cache $cache
}

function Get-CacheCloudflare {
    # StrictMode-sicher: liefert das cloudflare-Sub-Objekt eines Cache-Eintrags oder $null.
    param([object] $Entry)
    if ($Entry -and ($Entry.PSObject.Properties.Name -contains 'cloudflare')) {
        return $Entry.cloudflare
    }
    return $null
}

function Invoke-Deploy {
    <#
        Erstellt einen neuen Server gemaess config.json (Original-Deploy-Flow).
    #>
    param([Parameter(Mandatory)] [string] $Token,
          [Parameter(Mandatory)] [object] $Config,
          [string] $CloudInitPath)

    # Deploy-spezifische Pflichtfelder
    $required = @('serverName','location','serverType','image','enableIPv4','enableIPv6')
    foreach ($f in $required) {
        if (-not ($Config.PSObject.Properties.Name -contains $f)) {
            throw "Config-Feld '$f' fehlt in der Config (fuer deploy benoetigt)."
        }
    }

    # Server-Name aufloesen: %RANDOM% (bzw. %RANDOM:N%) -> Zufallsstring
    $serverName = Resolve-ServerName -Name $Config.serverName
    if ($serverName -ne $Config.serverName) {
        Write-Info "Server-Name aus Template '$($Config.serverName)' aufgeloest zu: $serverName"
    }

    # Cloudflare-Config auswerten (optional). %SERVERNAME% im dnsName -> $serverName
    $cf = Get-CloudflareConfig -Config $Config -ServerName $serverName
    if ($cf.Enabled) {
        Write-Info "Cloudflare-DNS aktiviert: $($cf.DnsName) (non-proxied)"
    }

    # --- cloud-init Datei laden ---
    if (-not $CloudInitPath) {
        $ciName = 'cloud-init.yaml'
        if ($Config.PSObject.Properties.Name -contains 'cloudInitFile' -and $Config.cloudInitFile) {
            $ciName = $Config.cloudInitFile
        }
        $CloudInitPath = Join-Path $PSScriptRoot $ciName
    }
    if (-not (Test-Path $CloudInitPath)) {
        throw "cloud-init Datei nicht gefunden: $CloudInitPath"
    }
    Write-Info "cloud-init wird geladen: $CloudInitPath"
    # Explizit UTF-8 lesen, sonst kann PS 5.1 mit -Raw Bytes durcheinander bringen
    $utf8NoBom = New-Object System.Text.UTF8Encoding $false
    $cloudInitContent = [System.IO.File]::ReadAllText($CloudInitPath, $utf8NoBom)

    # Cloudflare DNS-Name in die Erfolgs-Mail injizieren (Platzhalter __CLOUDFLARE_DNS__).
    # Bei deaktiviertem DNS wird die Platzhalter-Zeile komplett entfernt.
    if ($cf.Enabled) {
        $cloudInitContent = $cloudInitContent.Replace('__CLOUDFLARE_DNS__', $cf.DnsName)
    } else {
        $cloudInitContent = $cloudInitContent -replace '(?m)^.*__CLOUDFLARE_DNS__.*\r?\n', ''
    }

    # Hetzner-Limit pruefen: user_data ist auf 32 KiB begrenzt
    $ciBytes = [System.Text.Encoding]::UTF8.GetByteCount($cloudInitContent)
    Write-Info ("cloud-init Groesse: {0} Bytes ({1:N1} KB)" -f $ciBytes, ($ciBytes / 1KB))
    if ($ciBytes -gt 32768) {
        throw "cloud-init ist groesser als 32 KiB (Hetzner-Limit). Aktuell: $ciBytes Bytes"
    }

    # Sanity-Check: muss mit '#cloud-config' beginnen
    if ($cloudInitContent -notmatch '^\s*#cloud-config') {
        Write-Warn2 "cloud-init beginnt nicht mit '#cloud-config' - das ist ungewoehnlich."
    }

    # --- Resources dynamisch aufloesen ---
    $location   = Resolve-Location   -Token $Token -Name $Config.location
    $serverType = Resolve-ServerType -Token $Token -Name $Config.serverType -LocationName $location.name
    $image      = Resolve-Image      -Token $Token -Name $Config.image -Architecture $serverType.architecture

    # --- Server-Name Pruefung ---
    Write-Info "Pruefe ob Server-Name '$serverName' bereits existiert..."
    $existing = Get-AllPaged -Token $Token -Path "/servers?name=$serverName" -RootProperty 'servers'
    if ($existing -and $existing.Count -gt 0) {
        throw "Server mit Name '$serverName' existiert bereits (ID: $($existing[0].id), IP: $($existing[0].public_net.ipv4.ip)). Aendere 'serverName' in config.json oder loesche den vorhandenen Server."
    }
    Write-Ok "Server-Name ist frei."

    # --- Payload bauen ---
    $payload = @{
        name        = $serverName
        server_type = $serverType.name
        image       = $image.name
        location    = $location.name
        user_data   = $cloudInitContent
        start_after_create = $true
        public_net  = @{
            enable_ipv4 = [bool]$Config.enableIPv4
            enable_ipv6 = [bool]$Config.enableIPv6
        }
    }

    if ($Config.PSObject.Properties.Name -contains 'labels' -and $Config.labels) {
        # Labels: ConvertFrom-Json gibt PSCustomObject, in Hashtable konvertieren
        $lblHash = @{}
        foreach ($p in $Config.labels.PSObject.Properties) {
            $lblHash[$p.Name] = [string]$p.Value
        }
        if ($lblHash.Count -gt 0) {
            $payload['labels'] = $lblHash
        }
    }

    # --- Server erstellen ---
    Write-Host ""
    Write-Info "Erstelle Server '$serverName'..."
    Write-Host "  Location:    $($location.name) ($($location.city))"
    Write-Host "  Server-Type: $($serverType.name) ($($serverType.cores) vCPU / $($serverType.memory) GB RAM / $($serverType.disk) GB Disk)"
    Write-Host "  Image:       $($image.name)"
    Write-Host "  IPv4:        $($payload.public_net.enable_ipv4)"
    Write-Host "  IPv6:        $($payload.public_net.enable_ipv6)"
    Write-Host ""

    $createResponse = Invoke-HetznerApi -Method POST -Token $Token -Path '/servers' -Body $payload

    $server     = $createResponse.server
    $mainAction = $createResponse.action

    Write-Ok "Server angelegt. ID: $($server.id), Status: $($server.status)"

    # --- Auf Boot-Action warten ---
    if ($mainAction -and $mainAction.id) {
        Wait-ForAction -Token $Token -ActionId $mainAction.id -TimeoutSeconds 300
    }

    # --- Aktuelle Server-Info abrufen (IP koennte beim Create noch null sein) ---
    Start-Sleep -Seconds 2
    $srv = Get-ServerById -Token $Token -Id $server.id

    $ipv4 = $null
    $ipv6 = $null
    if ($srv.public_net.ipv4 -and $srv.public_net.ipv4.ip) { $ipv4 = $srv.public_net.ipv4.ip }
    if ($srv.public_net.ipv6 -and $srv.public_net.ipv6.ip) { $ipv6 = $srv.public_net.ipv6.ip }

    # --- Cloudflare DNS-Record anlegen/aktualisieren (non-proxied A-Record) ---
    $cfDnsName    = $null
    $cfRecordInfo = $null   # fuer den lokalen Cache (dnsName/zoneId/recordId)
    if ($cf.Enabled) {
        if ($ipv4) {
            try {
                Write-Info "Cloudflare: A-Record $($cf.DnsName) -> $ipv4 (non-proxied)..."
                $zone = Get-CloudflareZone     -Token $cf.Token -DnsName $cf.DnsName -AccountId $cf.AccountId
                $rec  = Set-CloudflareDnsRecord -Token $cf.Token -ZoneId $zone.id `
                              -Name $cf.DnsName -Ip $ipv4 -Ttl $cf.Ttl
                $cfDnsName = $cf.DnsName
                $cfRecordInfo = [PSCustomObject]@{
                    dnsName  = $cf.DnsName
                    zoneId   = $zone.id
                    recordId = $rec.RecordId
                }
                Write-Ok "Cloudflare DNS-Record $($rec.Status) (Zone: $($zone.name), TTL: $($cf.Ttl))."
            }
            catch {
                Write-Warn2 "Cloudflare DNS fehlgeschlagen: $($_.Exception.Message)"
            }
        }
        else {
            Write-Warn2 "Cloudflare DNS uebersprungen: Server hat keine IPv4 (enableIPv4=false?)."
        }
    }

    # --- Lokalen Server-Cache aktualisieren ---
    $cacheEntry = [PSCustomObject]@{
        id         = [long]$server.id
        name       = $srv.name
        ipv4       = $ipv4
        location   = $location.name
        serverType = $serverType.name
        createdAt  = (Get-Date).ToString('o')
        cloudflare = $cfRecordInfo
    }
    try {
        Set-ServerCacheEntry -Entry $cacheEntry
        Write-Info "Server im lokalen Cache gespeichert: $(Get-CachePath)"
    }
    catch {
        Write-Warn2 "Server-Cache konnte nicht geschrieben werden: $($_.Exception.Message)"
    }

    # --- Zusammenfassung ---
    Write-Host ""
    Write-Host "===================================================" -ForegroundColor Green
    Write-Host " Server-Provisioning erfolgreich" -ForegroundColor Green
    Write-Host "===================================================" -ForegroundColor Green
    Write-Host ""
    Write-Host "  Name:        $($srv.name)"
    Write-Host "  ID:          $($srv.id)"
    Write-Host "  Status:      $($srv.status)"
    Write-Host "  Datacenter:  $($srv.datacenter.name)"
    if ($ipv4)      { Write-Host "  IPv4:        $ipv4" }
    if ($ipv6)      { Write-Host "  IPv6:        $ipv6" }
    if ($cfDnsName) { Write-Host "  DNS:         $cfDnsName (Cloudflare, non-proxied)" }
    Write-Host ""
    Write-Host "  cloud-init laeuft jetzt im Hintergrund (~3-5 Minuten)."
    Write-Host "  Status-Mail kommt an die in cloud-init konfigurierte Adresse."
    Write-Host ""

    if ($ipv4) {
        Write-Host "  Sobald cloud-init fertig ist (via IP):" -ForegroundColor Cyan
        Write-Host "    SSH:    ssh cp@$ipv4" -ForegroundColor Cyan
        Write-Host "    PuTTY:  putty.exe -ssh root@$ipv4" -ForegroundColor Cyan
        Write-Host "    RDP:    mstsc /v:$ipv4" -ForegroundColor Cyan
        Write-Host ""
    }

    if ($cfDnsName) {
        Write-Host "  ... oder via DNS-Name (sobald der Record propagiert ist):" -ForegroundColor Cyan
        Write-Host "    SSH:    ssh cp@$cfDnsName" -ForegroundColor Cyan
        Write-Host "    PuTTY:  putty.exe -ssh root@$cfDnsName" -ForegroundColor Cyan
        Write-Host "    RDP:    mstsc /v:$cfDnsName" -ForegroundColor Cyan
        Write-Host ""
    }
}

# ============================================================
# Hauptablauf / Dispatcher
# ============================================================

# Kein Default: ohne explizite -Action wird NICHTS ausgefuehrt (kein versehentliches deploy).
if ([string]::IsNullOrWhiteSpace($Action)) {
    Write-Err2 "Keine Aktion angegeben. -Action ist Pflicht (es gibt keinen Default mehr)."
    Write-Host ""
    Write-Host "Verfuegbare Aktionen:" -ForegroundColor Cyan
    Write-Host "  deploy    Neuen Server aus config.json erstellen"
    Write-Host "  list      Alle Server mit ID anzeigen"
    Write-Host "  start     Server einschalten          (-ServerId noetig)"
    Write-Host "  shutdown  Sauber herunterfahren       (-ServerId noetig)"
    Write-Host "  poweroff  Hart ausschalten            (-ServerId noetig)"
    Write-Host "  reboot    Sauberer Neustart           (-ServerId noetig)"
    Write-Host "  reset     Harter Neustart             (-ServerId noetig)"
    Write-Host "  delete    Server loeschen             (-ServerId noetig)"
    Write-Host ""
    Write-Host "Beispiel: .\Manage-HetznerServer.ps1 -Action deploy" -ForegroundColor Cyan
    Write-Host "          .\Manage-HetznerServer.ps1 -Action list" -ForegroundColor Cyan
    exit 1
}

Write-Host ""
Write-Host "===================================================" -ForegroundColor Magenta
Write-Host " Hetzner Cloud Server Tool - Action: $Action" -ForegroundColor Magenta
Write-Host "===================================================" -ForegroundColor Magenta
Write-Host ""

# --- Config laden (apiToken wird fuer alle Aktionen gebraucht) ---
if (-not (Test-Path $ConfigPath)) {
    Write-Err2 "Config-Datei nicht gefunden: $ConfigPath"
    exit 1
}
Write-Info "Config wird geladen: $ConfigPath"
$config = Get-Content -Path $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json

if (-not ($config.PSObject.Properties.Name -contains 'apiToken')) {
    Write-Err2 "Config-Feld 'apiToken' fehlt in $ConfigPath"
    exit 1
}
$token = $config.apiToken
if ([string]::IsNullOrWhiteSpace($token) -or $token -eq 'YOUR_TOKEN_HERE') {
    Write-Err2 "apiToken ist leer oder Platzhalter. Bitte in config.json setzen."
    exit 1
}

# Aktionen, die zwingend eine -ServerId brauchen
$needsId = @('start','shutdown','poweroff','reboot','reset','delete')
if ($needsId -contains $Action -and $ServerId -le 0) {
    Write-Err2 "Action '$Action' benoetigt -ServerId <id>."
    Write-Err2 "Tipp: '.\Manage-HetznerServer.ps1 -Action list' zeigt alle IDs."
    exit 1
}

# User-facing Action -> Hetzner API-Action
$apiActionMap = @{
    start    = 'poweron'
    shutdown = 'shutdown'
    poweroff = 'poweroff'
    reboot   = 'reboot'
    reset    = 'reset'
}

try {
    switch ($Action) {
        'deploy' {
            Invoke-Deploy -Token $token -Config $config -CloudInitPath $CloudInitPath
        }
        'list' {
            Invoke-ListServers -Token $token
        }
        'delete' {
            $srv        = Get-ServerById -Token $token -Id $ServerId
            $cacheEntry = Get-ServerCacheEntry -Id $ServerId
            $cacheCf    = Get-CacheCloudflare -Entry $cacheEntry

            $dnsHint = ''
            if ($cacheCf -and $cacheCf.dnsName) {
                $dnsHint = " Cloudflare-DNS '$($cacheCf.dnsName)' wird ebenfalls entfernt."
            }
            Confirm-Or-Exit -Force:$Force `
                -Message "Server '$($srv.name)' (ID $ServerId, IPv4 $(Get-ServerIpv4 -Server $srv)) wird UNWIDERRUFLICH geloescht.$dnsHint"

            Remove-ServerById -Token $token -Id $ServerId -Wait

            # Cloudflare DNS-Record entfernen (Zone-/Record-ID stammen aus dem Cache).
            if ($cacheCf -and $cacheCf.recordId -and $cacheCf.zoneId) {
                $cfToken = $null
                if (($config.PSObject.Properties.Name -contains 'cloudflare') -and `
                    ($config.cloudflare.PSObject.Properties.Name -contains 'apiToken')) {
                    $cfToken = [string]$config.cloudflare.apiToken
                }
                if ([string]::IsNullOrWhiteSpace($cfToken) -or $cfToken -eq 'YOUR_CLOUDFLARE_API_TOKEN') {
                    Write-Warn2 "DNS-Record '$($cacheCf.dnsName)' nicht geloescht: kein gueltiger apiToken in config.cloudflare."
                }
                else {
                    try {
                        Remove-CloudflareDnsRecord -Token $cfToken -ZoneId $cacheCf.zoneId -RecordId $cacheCf.recordId
                        Write-Ok "Cloudflare DNS-Record '$($cacheCf.dnsName)' geloescht."
                    }
                    catch {
                        Write-Warn2 "Cloudflare DNS-Loeschung fehlgeschlagen: $($_.Exception.Message)"
                    }
                }
            }

            # Cache-Eintrag entfernen (falls vorhanden).
            if ($cacheEntry) {
                Remove-ServerCacheEntry -Id $ServerId
                Write-Info "Cache-Eintrag fuer Server $ServerId entfernt."
            }
        }
        default {
            # start / shutdown / poweroff / reboot / reset
            $apiAction = $apiActionMap[$Action]
            Invoke-ServerPowerAction -Token $token -Id $ServerId -ApiAction $apiAction -Wait
        }
    }
}
catch {
    Write-Err2 $_.Exception.Message
    exit 1
}

exit 0
