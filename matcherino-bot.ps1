# Matcherino-Bot fuer Discord
# Postet Brawl-Stars-Events von matcherino.com, bei denen es den Contributor-Pin gibt,
# und loescht die Nachricht wieder, wenn das Event vorbei ist.

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$Folder    = Split-Path -Parent $MyInvocation.MyCommand.Path
$StateFile = Join-Path $Folder 'gepostet.txt'
$LogFile   = Join-Path $Folder 'log.txt'
$ApiBase   = if ($env:MB_TEST_API) { $env:MB_TEST_API } else { 'https://api.matcherino.com' }
$PauseSec  = if ($env:MB_TEST_API) { 0 } else { 2 }
$HookRegex = 'https://(?:ptb\.|canary\.)?discord(?:app)?\.com/api/(?:v\d+/)?webhooks/\d+/[\w-]{20,}'

function Write-Log([string]$Text) {
    $line = '{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $Text
    Write-Host $line
    if ((Test-Path $LogFile) -and (Get-Item $LogFile).Length -gt 200KB) { Remove-Item $LogFile }
    Add-Content -Path $LogFile -Value $line -Encoding UTF8
}

function Find-Hook([string]$Text) {
    # Holt die URL auch dann heraus, wenn Leerzeichen oder anderer Text dabei sind
    $clean = $Text -replace '\s', ''
    if ($clean -match $HookRegex) {
        # Zweimal hintereinander eingefuegt? Dann nur die erste nehmen
        return ($Matches[0] -replace '(?<=.)https.*$', '')
    }
    return ''
}

function Get-Hook {
    if ($env:MB_TEST_HOOK) { return $env:MB_TEST_HOOK }
    if (-not $env:DISCORD_WEBHOOK) { return '' }
    $h = Find-Hook $env:DISCORD_WEBHOOK
    if (-not $h) { throw 'Das Secret DISCORD_WEBHOOK enthaelt keine gueltige Discord-Webhook-URL.' }
    return $h
}

function Get-Page([int]$Page) {
    $url = "$ApiBase/__api/events/recommended?gameId=122&page=$Page&pageSize=20"
    for ($try = 1; $try -le 3; $try++) {
        try {
            $r = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 90 -UserAgent 'Matcherino-Discord-Bot/1.0'
            # Bytes selbst als UTF-8 lesen, sonst gehen Emojis in Windows PowerShell kaputt
            $json = [Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray())
            return ($json | ConvertFrom-Json).body
        } catch {
            if ($try -eq 3) { throw }
            Start-Sleep -Seconds (5 * $try * [Math]::Sign($PauseSec))
        }
    }
}

function ConvertTo-Utc($Value) {
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    return [DateTimeOffset]::Parse([string]$Value, [Globalization.CultureInfo]::InvariantCulture).UtcDateTime
}

function Get-PinEvents {
    $found = @{}
    $page = 0
    do {
        try { $body = Get-Page $page }
        catch {
            if ($page -eq 0) { throw }
            Write-Log "Seite $page nicht geladen, mache mit dem Rest weiter: $($_.Exception.Message)"
            break
        }
        foreach ($e in @($body.contents)) {
            if ($null -eq $e -or $e.hasContributionPin -ne $true) { continue }
            if ($e.isDeleted -eq $true -or $null -ne $e.finalizedAt -or $e.status -eq 'closed' -or -not $e.startAt) { continue }
            $start = ConvertTo-Utc $e.startAt
            if ($start -le [DateTime]::UtcNow) { continue }
            $found[[string]$e.id] = [pscustomobject]@{ Id = [string]$e.id; Start = $start; Event = $e }
        }
        $page++
        Start-Sleep -Seconds $PauseSec
    } while ($page -lt [int]$body.pageCount -and $page -lt 40)
    return @($found.Values | Sort-Object Start)
}

function New-Embed($Item) {
    $e = $Item.Event
    $unix = [int64]($Item.Start - [datetime]'1970-01-01').TotalSeconds
    $title = ([string]$e.title).Trim()
    if (-not $title) { $title = "Tournament $($Item.Id)" }
    if ($title.Length -gt 200) { $title = $title.Substring(0, 200) }
    $prize = ([double]$e.balance / 100).ToString('0.00', [Globalization.CultureInfo]::InvariantCulture)
    $org = [string]$e.creator.displayName
    if (-not $org -or $org -match '\S+@\S+\.\S+') { $org = 'Unknown' }
    if ($org.Length -gt 100) { $org = $org.Substring(0, 100) }
    $fields = @(
        @{ name = 'Start'; value = "<t:${unix}:F>`n<t:${unix}:R>"; inline = $true },
        @{ name = 'Prize pool'; value = "`$$prize"; inline = $true }
    )
    if ([int]$e.bracketSize -gt 0) {
        $fields += @{ name = 'Teams'; value = "$([int]$e.bracketEntrants) / $([int]$e.bracketSize)"; inline = $true }
    }
    $embed = @{
        title  = $title
        url    = "https://matcherino.com/supercell/tournaments/$($Item.Id)"
        color  = 5227511
        fields = $fields
        footer = @{ text = "Contributor pin available - by $org" }
    }
    $img = [string]$e.meta.backgroundImg
    if ($img -match '^https://cdn\.matcherino\.com/') { $embed.thumbnail = @{ url = $img } }
    return $embed
}

function Get-ErrorCode($Err) {
    if ($Err.Exception.Response) { return [int]$Err.Exception.Response.StatusCode }
    return 0
}

function Send-Discord([string]$Hook, $Payload) {
    # Gibt die ID der neuen Nachricht zurueck
    $bytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Payload -Depth 8 -Compress))
    for ($try = 1; $try -le 5; $try++) {
        try {
            $r = Invoke-WebRequest -Uri "${Hook}?wait=true" -Method Post -Body $bytes -ContentType 'application/json; charset=utf-8' -UseBasicParsing -TimeoutSec 30
            return [string]([Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray()) | ConvertFrom-Json).id
        } catch {
            $code = Get-ErrorCode $_
            # Nur bei "zu schnell" nochmal senden, sonst koennte etwas doppelt gepostet werden
            if ($code -eq 429 -and $try -lt 5) { Start-Sleep -Seconds (5 * $try * [Math]::Sign($PauseSec)); continue }
            throw "Discord hat die Nachricht nicht angenommen (Fehler $code)."
        }
    }
}

function Remove-DiscordMessage([string]$Hook, [string]$MessageId) {
    for ($try = 1; $try -le 5; $try++) {
        try {
            Invoke-WebRequest -Uri "$Hook/messages/$MessageId" -Method Delete -UseBasicParsing -TimeoutSec 30 | Out-Null
            return
        } catch {
            $code = Get-ErrorCode $_
            if ($code -eq 404) { return }   # schon von Hand geloescht
            if ($code -eq 429 -and $try -lt 5) { Start-Sleep -Seconds (5 * $try * [Math]::Sign($PauseSec)); continue }
            throw "Discord hat das Loeschen nicht angenommen (Fehler $code)."
        }
    }
}

function Test-EventOver([string]$Id, [int64]$StartUnix) {
    # $true = Event ist sicher vorbei. Im Zweifel $false, dann bleibt die Nachricht stehen.
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    try {
        $r = Invoke-WebRequest -Uri "$ApiBase/__api/bounties/findById?id=$Id" -UseBasicParsing -TimeoutSec 60 -UserAgent 'Matcherino-Discord-Bot/1.0'
        $e = ([Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray()) | ConvertFrom-Json).body
    } catch {
        return ((Get-ErrorCode $_) -eq 404)
    }
    if ($null -eq $e) { return $false }
    if ($e.isDeleted -eq $true -or $null -ne $e.finalizedAt -or $e.status -eq 'closed') { return $true }
    if ($e.hasContributionPin -eq $false) { return $true }
    # Manche Veranstalter schliessen ihr Event nie: spaetestens 24 Stunden nach Start weg
    $start = $StartUnix
    if ($e.startAt) { $start = [int64]((ConvertTo-Utc $e.startAt) - [datetime]'1970-01-01').TotalSeconds }
    return ($start -gt 0 -and $now -gt ($start + 86400))
}

# Eine Zeile pro Event: EventID;NachrichtenID;Startzeit  (ohne NachrichtenID = schon geloescht)
function Read-State {
    $state = [ordered]@{}
    if (Test-Path $StateFile) {
        foreach ($l in Get-Content $StateFile) {
            $p = "$l;;".Split(';')
            if ($p[0].Trim()) { $state[$p[0].Trim()] = @{ Msg = $p[1].Trim(); Start = $p[2].Trim() } }
        }
    }
    return $state
}

function Save-State($State) {
    $lines = @($State.Keys | ForEach-Object { "$_;$($State[$_].Msg);$($State[$_].Start)" })
    Set-Content -Path $StateFile -Value $lines -Encoding ASCII
}

function Invoke-Bot {
    $hook = Get-Hook
    $state = Read-State
    Write-Log 'Suche Events mit Pin (kann ein paar Minuten dauern) ...'
    $events = @(Get-PinEvents)
    $new = @($events | Where-Object { -not $state.Contains($_.Id) })
    Write-Log "$($events.Count) kommende Events mit Pin, davon $($new.Count) neu."
    if (-not $hook) {
        Write-Log 'Nur Test: Das Secret DISCORD_WEBHOOK fehlt noch, es wird nichts gepostet.'
        return
    }

    # 1. Vorbei? Dann Nachricht loeschen
    $live = @{}
    foreach ($e in $events) { $live[$e.Id] = $true }
    $gone = 0
    foreach ($id in @($state.Keys)) {
        if (-not $state[$id].Msg -or $live.ContainsKey($id)) { continue }
        $start = [int64]0
        [void][int64]::TryParse($state[$id].Start, [ref]$start)
        if (Test-EventOver $id $start) {
            Remove-DiscordMessage $hook $state[$id].Msg
            $state[$id] = @{ Msg = ''; Start = '' }
            Save-State $state
            $gone++
        }
        Start-Sleep -Seconds $PauseSec
    }
    Write-Log "$gone Nachrichten zu vergangenen Events geloescht."

    # 2. Neue Events posten, eine Nachricht pro Event
    foreach ($item in $new) {
        $payload = @{
            username         = 'Matcherino Events'
            embeds           = @(New-Embed $item)
            allowed_mentions = @{ parse = @() }
        }
        $msg = Send-Discord $hook $payload
        $unix = [int64]($item.Start - [datetime]'1970-01-01').TotalSeconds
        $state[$item.Id] = @{ Msg = $msg; Start = "$unix" }
        Save-State $state
        Start-Sleep -Seconds $PauseSec
    }
    Write-Log 'Fertig.'
}

try { Invoke-Bot }
catch {
    Write-Log "FEHLER: $($_.Exception.Message)"
    exit 1
}
