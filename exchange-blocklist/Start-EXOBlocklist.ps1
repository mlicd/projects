#Requires -Version 7
# Local single-page app that adds/removes sender domains on an Exchange Online transport rule.
param([string]$ConfigPath = (Join-Path $PSScriptRoot 'config.psd1'))
$ErrorActionPreference = 'Stop'

if (-not (Test-Path $ConfigPath)) {
    throw "Config not found: $ConfigPath. Copy config.example.psd1 to config.psd1 and edit it."
}
$cfg          = Import-PowerShellDataFile $ConfigPath
$Mock         = [bool]$cfg.MockMode
$MaxRuleChars = 7000   # transport rules are capped at ~8 KB; keep headroom
$MaxBatch     = 200    # max entries per submission
$Protected    = @($cfg.ProtectedDomains | ForEach-Object { $_.ToLower() })
$LogFile      = Join-Path $PSScriptRoot 'changes.log'
$Origin       = "http://localhost:$($cfg.Port)"
$MockRules    = [ordered]@{ $cfg.RulePrefix = @('blocked-example.com') }

# ---------- Exchange ----------
function Connect-Exo {
    Import-Module ExchangeOnlineManagement
    $p = @{
        AppId        = $cfg.AppId
        Organization = $cfg.Organization
        ShowBanner   = $false
        CommandName  = 'Get-TransportRule', 'Set-TransportRule'   # load only what we use
    }
    if ($cfg.CertificateThumbprint) { $p.CertificateThumbprint = $cfg.CertificateThumbprint }
    else {
        $p.CertificateFilePath = $cfg.CertificatePath
        $p.CertificatePassword = Read-Host 'Certificate (.pfx) password' -AsSecureString
    }
    Connect-ExchangeOnline @p
}

function Get-Rules {
    if ($Mock) {
        return $MockRules.GetEnumerator() | ForEach-Object { [pscustomobject]@{ Name = $_.Key; Domains = @($_.Value) } }
    }
    Get-TransportRule | Where-Object Name -like "$($cfg.RulePrefix)*" | Sort-Object Name | ForEach-Object {
        [pscustomobject]@{ Name = $_.Name; Domains = @($_.SenderDomainIs | ForEach-Object { "$_".ToLower() }) }
    }
}

function Set-RuleDomains([string]$Name, [string[]]$Domains) {
    if ($Mock) { $MockRules[$Name] = $Domains; return }
    Set-TransportRule -Identity $Name -SenderDomainIs $Domains
}

# ---------- Domain logic ----------
function Get-NormalDomain([string]$Raw) {
    $d = "$Raw".Trim().ToLower() -replace '^[a-z]+://', '' -replace '/.*$', ''
    if ($d.Contains('@')) { $d = $d.Split('@')[-1] }          # accept a full address
    $d = $d.TrimEnd('.')
    if ($d -notmatch '^(?=.{1,253}$)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$') {
        throw "Not a valid domain: '$Raw'"
    }
    $d
}

function Write-Log([string]$Text) { Add-Content $LogFile "$(Get-Date -Format s)`t$Text" }

function Add-Domains([string]$Text) {
    # Accepts one or more domains/addresses/URLs separated by spaces, commas, semicolons or new lines.
    $tokens = @($Text -split '[\s,;]+' | Where-Object { $_ })
    if (-not $tokens) { throw 'Enter at least one domain.' }
    if ($tokens.Count -gt $MaxBatch) { throw "Too many entries ($($tokens.Count)); the limit is $MaxBatch per submission." }

    $rules = @(Get-Rules)
    if (-not $rules) { throw "No transport rule named '$($cfg.RulePrefix)*' found." }

    $added = [System.Collections.Generic.List[string]]::new()
    $skipped = [System.Collections.Generic.List[object]]::new()
    $rejected = [System.Collections.Generic.List[object]]::new()
    $known = [System.Collections.Generic.HashSet[string]]::new([string[]]@($rules.Domains | Where-Object { $_ }))

    # Normalize first; then handle parents before subdomains so "x.com sub.x.com" adds only x.com.
    $candidates = foreach ($t in $tokens) {
        try { [pscustomobject]@{ Input = $t; Domain = (Get-NormalDomain $t) } }
        catch { $rejected.Add(@{ input = $t; reason = 'not a valid domain' }) }
    }
    $target = $rules[-1]
    $new = [System.Collections.Generic.List[string]]::new([string[]]@($target.Domains | Where-Object { $_ }))

    foreach ($c in @($candidates | Sort-Object { $_.Domain.Split('.').Count }, Domain)) {
        $d = $c.Domain
        if ($Protected | Where-Object { $d -eq $_ -or $_.EndsWith(".$d") }) { $rejected.Add(@{ input = $c.Input; reason = 'protected domain' }); continue }
        if ($known.Contains($d)) { $skipped.Add(@{ domain = $d; reason = 'already blocked' }); continue }
        $parent = $known | Where-Object { $d.EndsWith(".$_") } | Select-Object -First 1
        if ($parent) { $skipped.Add(@{ domain = $d; reason = "covered by $parent" }); continue }
        if (((@($new) + $d) -join ';').Length -gt $MaxRuleChars) {
            $rejected.Add(@{ input = $c.Input; reason = "rule '$($target.Name)' is full: copy it in the admin center as '$($cfg.RulePrefix) $($rules.Count + 1)'" })
            continue
        }
        $new.Add($d); $added.Add($d); [void]$known.Add($d)
    }

    if ($added.Count) {
        Set-RuleDomains $target.Name $new.ToArray()          # one Exchange write for the whole batch
        $target.Domains = $new.ToArray()                     # update locally instead of re-reading
        foreach ($d in $added) { Write-Log "ADD`t$d`t$($target.Name)" }
    }
    $msg = "Added $($added.Count)" + $(if ($added.Count) { " to '$($target.Name)'" }) +
           ", skipped $($skipped.Count), rejected $($rejected.Count)."
    @{ message = $msg; added = $added.ToArray(); skipped = $skipped.ToArray(); rejected = $rejected.ToArray(); rules = $rules }
}

function Remove-Domain([string]$Raw) {
    $d = Get-NormalDomain $Raw
    $rules = @(Get-Rules)
    $rule = $rules | Where-Object { $_.Domains -contains $d } | Select-Object -First 1
    if (-not $rule) { throw "$d is not in any managed rule." }
    $new = @($rule.Domains | Where-Object { $_ -ne $d })
    # An empty SenderDomainIs removes the condition, and the rule would then match ALL mail.
    if ($new.Count -eq 0) { throw "Refusing to remove the last domain from '$($rule.Name)'." }
    Set-RuleDomains $rule.Name $new
    $rule.Domains = $new
    Write-Log "REMOVE`t$d`t$($rule.Name)"
    @{ message = "Removed $d from '$($rule.Name)'."; rules = $rules }
}

# ---------- HTTP ----------
function Send($Ctx, [int]$Code, $Body, [string]$Type = 'application/json') {
    $bytes = if ($Body -is [byte[]]) { $Body } else { [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json $Body -Depth 5 -Compress)) }
    $Ctx.Response.StatusCode  = $Code
    $Ctx.Response.ContentType = "$Type; charset=utf-8"
    $Ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $Ctx.Response.Close()
}

function Invoke-Request($Ctx) {
    $req   = $Ctx.Request
    $route = "$($req.HttpMethod) $($req.Url.AbsolutePath)"
    # Only accept connections from this machine, whatever the firewall allows.
    $remote = $req.RemoteEndPoint.Address
    if ($remote.IsIPv4MappedToIPv6) { $remote = $remote.MapToIPv4() }
    if (-not [System.Net.IPAddress]::IsLoopback($remote)) {
        $Ctx.Response.StatusCode = 403; $Ctx.Response.Close(); return
    }
    try {
        if ($route -eq 'GET /') { Send $Ctx 200 $Html 'text/html'; return }
        if ($route -eq 'GET /api/domains') { Send $Ctx 200 @{ rules = @(Get-Rules) }; return }
        if ($route -in 'POST /api/add', 'POST /api/remove') {
            # Blocks other websites from posting to this local server (CSRF).
            if ($req.Headers['Origin'] -ne $Origin -or $req.ContentType -notlike 'application/json*') {
                Send $Ctx 403 @{ error = 'Forbidden' }; return
            }
            $body = [IO.StreamReader]::new($req.InputStream).ReadToEnd() | ConvertFrom-Json
            $result = if ($route -eq 'POST /api/add') { Add-Domains $body.input } else { Remove-Domain $body.domain }
            Send $Ctx 200 $result; return
        }
        Send $Ctx 404 @{ error = 'Not found' }
    }
    catch { Send $Ctx 400 @{ error = $_.Exception.Message } }
}

# ---------- Main ----------
if (-not $Mock) { Connect-Exo }
$Html = [IO.File]::ReadAllBytes((Join-Path $PSScriptRoot 'index.html'))
$listener = [System.Net.HttpListener]::new()
$listener.Prefixes.Add("$Origin/")
$listener.Start()
Write-Host "$(if ($Mock) { '[MOCK MODE] ' })Open $Origin   (Ctrl+C to stop)"
try {
    while ($listener.IsListening) {
        $task = $listener.GetContextAsync()
        while (-not $task.AsyncWaitHandle.WaitOne(500)) { }   # keeps Ctrl+C responsive
        Invoke-Request $task.GetAwaiter().GetResult()
    }
}
finally {
    $listener.Stop()
    if (-not $Mock) { Disconnect-ExchangeOnline -Confirm:$false }
}
