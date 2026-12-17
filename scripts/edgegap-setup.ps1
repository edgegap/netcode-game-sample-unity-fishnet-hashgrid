<#
Sets up the Edgegap side of FishNet through the Edgegap API, no dashboard needed:
  registry -> short-lived credentials -> docker push -> app + version -> matchmaker (create, start, URL + token)

  $env:EDGEGAP_API_TOKEN = "token <your API token>"      # dashboard: User Settings > Tokens
  ./scripts/edgegap-setup.ps1 -Image fishnet-server:<tag>   # the image the Edgegap plugin built (Containerize with Docker)

Options:
  -Image <local image>   push it and create the app version (omit to only prepare registry, app and matchmaker)
  -Tag <tag>             image tag and version name, default: UTC YYYYMMDD-HHMM
  -App <name>            default: fishnet-webgl-matchmaker
  -Name <name>           matchmaker instance name, default: fishnet-webgl (reused when it exists)
  -Only registry|matchmaker   run one half, default: both
  -Delete                stop and delete the matchmaker instance
The matchmaker URL and token are printed only, never written to tracked files.
#>
param(
  [string]$Image = $env:IMAGE,
  [string]$Tag = $(if ($env:EDGEGAP_TAG) { $env:EDGEGAP_TAG } else { (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmm') }),
  [string]$App = $(if ($env:EDGEGAP_APP) { $env:EDGEGAP_APP } else { 'fishnet-webgl-matchmaker' }),
  [string]$Name = $(if ($env:EDGEGAP_NAME) { $env:EDGEGAP_NAME } else { 'fishnet-webgl' }),
  [ValidateSet('all', 'registry', 'matchmaker')][string]$Only = 'all',
  [switch]$Delete
)
$ErrorActionPreference = 'Stop'
if (-not $env:EDGEGAP_API_TOKEN) { throw 'Set EDGEGAP_API_TOKEN (the value starts with "token ").' }
$auth = $env:EDGEGAP_API_TOKEN
if ($auth -notmatch '^(token|Bearer) ') { $auth = "token $auth" }
$Api = if ($env:EDGEGAP_API_URL) { $env:EDGEGAP_API_URL } else { 'https://api.edgegap.com' }
$Repo = Join-Path (Split-Path -Parent $PSScriptRoot) 'Fishnet_v4.1.6R_WebGL_Matchmaker'

function Call($Method, $Path, $Body = $null, [int[]]$Ok = @()) {
  $req = @{ Method = $Method; Uri = "$Api$Path"; Headers = @{ authorization = $auth }; UseBasicParsing = $true }
  if ($null -ne $Body) { $req.Body = ($Body | ConvertTo-Json -Depth 12); $req.ContentType = 'application/json' }
  $code = 0; $text = ''
  try { $r = Invoke-WebRequest @req; $code = [int]$r.StatusCode; $text = [string]$r.Content }
  catch {
    if ($_.Exception.Response) {
      $code = [int]$_.Exception.Response.StatusCode
      $text = if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $_.ErrorDetails.Message }
              else { try { (New-Object IO.StreamReader($_.Exception.Response.GetResponseStream())).ReadToEnd() } catch { '' } }
    } else { throw "$Method $Path -> $($_.Exception.Message)" }
  }
  if ($code -ge 400 -and $Ok -notcontains $code) { throw "$Method $Path -> $code $($text.Substring(0, [Math]::Min(400, $text.Length)))" }
  [pscustomobject]@{ Status = $code; Json = $(if ($text) { $text | ConvertFrom-Json } else { $null }) }
}

function Setup-Registry {
  $reg = (Call POST '/v3/container-registry').Json
  $reg_host = if ($reg.registry_host) { $reg.registry_host } else { 'registry.edgegap.com' }
  Write-Host "Registry: $reg_host/$($reg.project)"
  $icon = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=='
  Call POST '/v1/app' @{ name = $App; is_active = $true; image = $icon } @(409) | Out-Null
  Write-Host "App: $App"
  if (-not $Image) { Write-Host 'No -Image given: registry and app are ready; run again with -Image to push and create the version.'; return }
  $cred = (Call POST '/v3/container-registry/short-lived-credentials' @{ label = 'fishnet-setup' }).Json
  $remote = "$reg_host/$($reg.project)/${App}:$Tag"
  try {
    docker tag $Image $remote; if ($LASTEXITCODE) { throw 'docker tag failed' }
    for ($i = 1; ; $i++) { # new credentials can take a few seconds to be accepted
      $cred.secret | docker login $reg_host --username $cred.username --password-stdin
      docker push $remote
      if ($LASTEXITCODE -eq 0) { break }
      if ($i -ge 4) { throw 'docker push failed' }
      Start-Sleep 5
    }
  } finally {
    Call DELETE "/v3/container-registry/short-lived-credentials/$($cred.id)" $null @(404) | Out-Null
    docker logout $reg_host *> $null
  }
  $tagOnly = @{ docker_tag = $Tag; docker_image = "$($reg.project)/$App" }
  $upd = Call PATCH "/v1/app/$App/version/$Tag" $tagOnly @(404)
  if ($upd.Status -eq 404) {
    $body = @{
      name = $Tag; is_active = $true; docker_repository = $reg_host; registry_profile = 'Edgegap'
      req_cpu = 1024; req_memory = 2048; req_video = 0; max_duration = 60
      ports = @(@{ port = 7770; protocol = 'WS'; to_check = $true; tls_upgrade = $true; name = 'gameport' })
    } + $tagOnly
    Call POST "/v1/app/$App/version" $body | Out-Null
  }
  Write-Host "Version: $Tag (port gameport 7770/WS with TLS upgrade)"
}

function Wait-Status($Id, $Want) {
  for ($i = 0; $i -lt 60; $i++) {
    if ((Call GET "/v3/managed-services/matchmaking/instances/$Id").Json.status -eq $Want) { return }
    Start-Sleep 5
  }
}

function Setup-Matchmaker {
  $list = (Call GET '/v3/managed-services/matchmaking/instances?limit=100').Json.data
  $inst = $list | Where-Object { $_.name -eq $Name } | Select-Object -First 1
  if ($Delete) {
    if (-not $inst) { Write-Host "Matchmaker '$Name' not found"; return }
    if ($inst.status -ne 'stopped') { Call POST "/v3/managed-services/matchmaking/instances/$($inst.id)/stop" | Out-Null; Wait-Status $inst.id 'stopped' }
    Call DELETE "/v3/managed-services/matchmaking/instances/$($inst.id)" | Out-Null
    Write-Host "Matchmaker '$Name' deleted"; return
  }
  if (-not $inst) {
    $config = Get-Content (Join-Path $Repo 'matchmaker-config.json') -Raw | ConvertFrom-Json
    $config.PSObject.Properties.Remove('version') # the service version is set on the instance
    foreach ($p in $config.profiles.PSObject.Properties) { $p.Value.application.name = $App; $p.Value.application.version = $Tag }
    $inst = (Call POST '/v3/managed-services/matchmaking/instances' @{
      name = $Name; description = 'FishNet SpaceEdge sample'; config = $config; tier = 'free'; location = $null; service_version = '3.3.3' }).Json
    Write-Host "Matchmaker '$Name' created"
  } else { Write-Host "Matchmaker '$Name' reused (its profile keeps the application version it has; edit it with PATCH, or delete it with -Delete)" }
  if ($inst.status -ne 'running') { Call POST "/v3/managed-services/matchmaking/instances/$($inst.id)/start" $null @(409) | Out-Null }
  $access = $null
  for ($i = 0; $i -lt 60; $i++) {
    $a = (Call GET "/v3/managed-services/matchmaking/instances/$($inst.id)/access" $null @(404, 409)).Json
    if ($a -and $a.url) { $access = $a; break }
    Start-Sleep 5
  }
  if (-not $access) { throw 'The matchmaker did not start in time.' }
  Write-Host ''
  Write-Host "Matchmaker URL:   $($access.url)"
  Write-Host "Matchmaker token: $($access.token)"
  Write-Host 'Put both on the Edgegap object (Edgegap Matchmaking Client: Base Url, Auth Token), or pass -edgegapBaseUrl / -edgegapAuthToken to EdgegapSceneSetup, then tick Use Edgegap Matchmaker. Do not commit them.'
  Write-Host 'Free-tier matchmakers run 3 hours; run this script again to start it again.'
}

if ($Delete) { Setup-Matchmaker }
else {
  if ($Only -ne 'matchmaker') { Setup-Registry }
  if ($Only -ne 'registry') { Setup-Matchmaker }
}
