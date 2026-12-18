# Battery-Emulator logger. Double-click Start-BatteryLog.cmd to run it.
# First run asks for the board address and web login and remembers them.
# Every run writes into a new folder under battery-logs next to this script.
param(
  [string]$Url = "",
  [string]$MainUrl = "",
  [int]$IntervalSeconds = 10,
  [string]$OutDir = "",
  [int]$MaxCells = 0,
  [string]$InputFile = "",
  [string]$MainInputFile = "",
  [string]$CanLogUrl = "",
  [string]$CanLogInputFile = "",
  [switch]$UseCanLog,
  [switch]$Once,
  [switch]$Reconfigure,
  [int]$UploadMinutes = 60,
  [string]$UploadRepo = "",
  [switch]$NoUpload
)

# ishiev (2026-11-19)
$DefaultBoardUrl = "http://192.168.68.109"
$DefaultUser = "admin"
$DefaultUploadRepo = "xtremal/battery-logs"

Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture

if ($IntervalSeconds -lt 2) {
  $IntervalSeconds = 2
}
if ($UploadMinutes -lt 5) {
  $UploadMinutes = 5
}
try {
  [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12
} catch {
}

$ScriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$ConfigPath = Join-Path $ScriptDir "log-cellmonitor.config.json"
$Offline = ($InputFile -ne "")

if ($OutDir -eq "") {
  $OutDir = Join-Path (Join-Path $ScriptDir "battery-logs") (Get-Date).ToString("yyyy-MM-dd_HH-mm-ss")
}
$OutDir = (New-Item -ItemType Directory -Force -Path $OutDir).FullName

$CompactCsv = Join-Path $OutDir "battery_log.csv"
$EventsCsv = Join-Path $OutDir "battery_events.csv"
$RjxzsCanCsv = Join-Path $OutDir "rjxzs_can_status.csv"
$ErrorLog = Join-Path $OutDir "cellmonitor_errors.log"
$SummaryFile = Join-Path $OutDir "summary.txt"
$BoardEventsCsv = Join-Path $OutDir "board_events.csv"
$MoreBatteryInfoFile = Join-Path $OutDir "more_battery_info.txt"
$script:LastEventKey = ""
$script:LastOpenMosEventAt = $null
$script:AuthHeader = ""
$script:UseLivePage = $true
$script:UseAdvancedPage = $true
$script:CsvState = @{}
$script:ErrorState = @{}
$script:Energy = @{
  Clock = [System.Diagnostics.Stopwatch]::StartNew()
  LastAt = $null
  LastPowerW = $null
  LastCurrentA = $null
  DischargedWh = 0.0
  ChargedWh = 0.0
  DischargedAh = 0.0
  ChargedAh = 0.0
  MeasuredSeconds = 0.0
  GapSeconds = 0.0
}
$script:Upload = @{
  Token = ""
  Repo = ""
  RunName = [System.IO.Path]::GetFileName($OutDir)
  SentLines = @{}
  Parts = @{}
  NextAt = 120.0
}
$script:BoardEvents = @{
  Seen = @{}
  NextAt = 0.0
  FirstPoll = $true
}
$script:LastAdvancedText = ""
$script:Stats = @{
  StartedAt = Get-Date
  LastSampleAt = $null
  SamplesOk = 0
  SamplesFailed = 0
  FirstRemainingKwh = $null
  LastRemainingKwh = $null
  FirstSocPct = $null
  LastSocPct = $null
}

function Get-TimestampText {
  return (Get-Date).ToString("yyyy-MM-ddTHH:mm:sszzz")
}

# Repeated identical errors are written once, then every 30th time.
function Write-ErrorLine {
  param(
    [string]$Category,
    [string]$Message
  )

  $state = $script:ErrorState[$Category]
  if ($null -ne $state -and $state.Message -eq $Message) {
    $state.Repeats++
    if (($state.Repeats % 30) -ne 0) {
      return
    }
    $Message = "$Message (repeated $($state.Repeats) times)"
  } else {
    $script:ErrorState[$Category] = @{ Message = $Message; Repeats = 1 }
  }

  $line = "{0} {1} {2}" -f (Get-TimestampText), $Category, $Message
  try {
    [System.IO.File]::AppendAllText($ErrorLog, $line + "`r`n")
  } catch {
  }
  Write-Warning $line
}

function Clear-ErrorLine {
  param([string]$Category)

  if ($script:ErrorState.ContainsKey($Category)) {
    $script:ErrorState.Remove($Category)
    Write-Host ("{0} {1} recovered" -f (Get-TimestampText), $Category)
  }
}

function Get-HttpStatusCode {
  param($ErrorRecord)

  try {
    $response = $ErrorRecord.Exception.Response
    if ($null -ne $response) {
      return [int]$response.StatusCode
    }
  } catch {
  }
  return 0
}

function ConvertTo-BaseUrl {
  param([string]$Address)

  $text = $Address.Trim()
  if ($text -eq "") {
    return ""
  }
  if ($text -notmatch "^[a-zA-Z][a-zA-Z0-9+.-]*://") {
    $text = "http://" + $text
  }
  $uri = [System.Uri]$text
  return $uri.GetLeftPart([System.UriPartial]::Authority)
}

function Set-AuthHeader {
  param(
    [string]$User,
    [string]$Password
  )

  if ($User -eq "") {
    $script:AuthHeader = ""
    return
  }
  $bytes = [System.Text.Encoding]::UTF8.GetBytes($User + ":" + $Password)
  $script:AuthHeader = "Basic " + [System.Convert]::ToBase64String($bytes)
}

function Protect-Text {
  param([string]$Text)

  if ($Text -eq "") {
    return ""
  }
  $secure = ConvertTo-SecureString -String $Text -AsPlainText -Force
  return ConvertFrom-SecureString -SecureString $secure
}

function Unprotect-Text {
  param([string]$Text)

  if ($Text -eq "") {
    return ""
  }
  $secure = ConvertTo-SecureString -String $Text
  return (New-Object System.Net.NetworkCredential("", $secure)).Password
}

function Get-JsonText {
  param(
    $Object,
    [string]$Name
  )

  $property = $Object.PSObject.Properties[$Name]
  if ($null -eq $property -or $null -eq $property.Value) {
    return ""
  }
  return [string]$property.Value
}

function Read-SavedConfig {
  if (-not (Test-Path -LiteralPath $ConfigPath)) {
    return $null
  }
  try {
    $saved = Get-Content -Raw -LiteralPath $ConfigPath | ConvertFrom-Json
    return @{
      Url = Get-JsonText $saved "url"
      User = Get-JsonText $saved "user"
      Password = Unprotect-Text (Get-JsonText $saved "password")
      UploadRepo = Get-JsonText $saved "upload_repo"
      UploadToken = Unprotect-Text (Get-JsonText $saved "upload_token")
      UploadAsked = ((Get-JsonText $saved "upload_asked") -eq "True")
    }
  } catch {
    Write-Warning "Saved settings could not be read, asking again. ($($_.Exception.Message))"
    return $null
  }
}

# Password and token are stored encrypted for the current Windows user only.
function Save-Config {
  param([hashtable]$Config)

  $json = [pscustomobject]@{
    url = $Config.Url
    user = $Config.User
    password = Protect-Text $Config.Password
    upload_repo = $Config.UploadRepo
    upload_token = Protect-Text $Config.UploadToken
    upload_asked = [string]$Config.UploadAsked
  } | ConvertTo-Json
  [System.IO.File]::WriteAllText($ConfigPath, $json)
}

function Read-SecretFromUser {
  param([string]$Prompt)

  $secure = Read-Host $Prompt -AsSecureString
  return (New-Object System.Net.NetworkCredential("", $secure)).Password
}

function Read-ConfigFromUser {
  param(
    [string]$DefaultUrl,
    [string]$DefaultUser
  )

  while ($true) {
    $address = Read-Host "Board address (IP) [Enter = $DefaultUrl]"
    if ($address.Trim() -eq "") {
      $address = $DefaultUrl
    }
    try {
      $base = ConvertTo-BaseUrl $address
    } catch {
      $base = ""
    }
    if ($base -ne "") {
      break
    }
    Write-Host "That does not look like an address."
  }

  $user = (Read-Host "Web username [Enter = $DefaultUser, - = the board has no login]").Trim()
  if ($user -eq "") {
    $user = $DefaultUser
  } elseif ($user -eq "-") {
    $user = ""
  }
  $password = ""
  if ($user -ne "") {
    $password = Read-SecretFromUser "Web password for $user"
  }
  return @{ Url = $base; User = $user; Password = $password }
}

# Returns "ok", "auth" (wrong login) or "unreachable".
function Test-Board {
  try {
    [void](Get-MainPageContent -Attempts 1)
    return "ok"
  } catch {
    if ((Get-HttpStatusCode $_) -eq 401) {
      return "auth"
    }
    Write-Host "  $($_.Exception.Message)"
    return "unreachable"
  }
}

function Initialize-Connection {
  $saved = Read-SavedConfig
  $config = $null
  $asked = $false
  if ($Url -ne "") {
    $config = @{ Url = (ConvertTo-BaseUrl $Url); User = $DefaultUser; Password = "" }
    if ($null -ne $saved -and $saved.Url -eq $config.Url) {
      $config = $saved
    }
  } elseif (-not $Reconfigure) {
    $config = $saved
  }

  while ($true) {
    if ($null -eq $config) {
      if ($null -eq $saved -and -not $asked -and -not $Reconfigure) {
        # First run: the defaults are used, only the password is asked.
        Write-Host "Board: $DefaultBoardUrl   user: $DefaultUser"
        $config = @{ Url = $DefaultBoardUrl; User = $DefaultUser; Password = (Read-SecretFromUser "Web password for $DefaultUser") }
      } else {
        $promptUrl = $DefaultBoardUrl
        $promptUser = $DefaultUser
        if ($null -ne $saved) {
          $promptUrl = $saved.Url
          if ($saved.User -ne "") {
            $promptUser = $saved.User
          }
        }
        $config = Read-ConfigFromUser -DefaultUrl $promptUrl -DefaultUser $promptUser
      }
      $asked = $true
    }

    $script:BaseUrl = $config.Url
    $script:Url = $config.Url + "/cellmonitor"
    Set-AuthHeader -User $config.User -Password $config.Password
    Write-Host "Checking $($config.Url) ..."
    $result = Test-Board

    if ($result -eq "ok") {
      break
    }
    if ($result -eq "auth") {
      Write-Host "The board refused the username or password. Enter them again."
      $config = $null
      $asked = $true
      continue
    }
    if ($asked) {
      $answer = Read-Host "The board did not answer. Enter = type the address again, K = keep it and wait for the board"
      if ($answer.Trim().ToUpperInvariant() -ne "K") {
        $config = $null
        continue
      }
    } else {
      Write-Host "The board did not answer. Logging starts anyway and retries until it does."
      Write-Host "Wrong address? Close this window and delete $ConfigPath"
    }
    break
  }

  foreach ($key in @("UploadRepo", "UploadToken")) {
    if (-not $config.ContainsKey($key)) {
      $config[$key] = if ($null -ne $saved) { $saved[$key] } else { "" }
    }
  }
  if (-not $config.ContainsKey("UploadAsked")) {
    $config["UploadAsked"] = if ($null -ne $saved) { $saved.UploadAsked } else { $false }
  }
  if ($UploadRepo -ne "") {
    $config.UploadRepo = $UploadRepo
  } elseif ($config.UploadRepo -eq "") {
    $config.UploadRepo = $DefaultUploadRepo
  }

  if (-not $NoUpload -and ($Reconfigure -or -not $config.UploadAsked)) {
    Write-Host ""
    Write-Host "Logs can be uploaded to https://github.com/$($config.UploadRepo) every $UploadMinutes minutes."
    $token = Read-SecretFromUser "GitHub token for that repository (just Enter = no change / no upload)"
    if ($token.Trim() -ne "") {
      $config.UploadToken = $token.Trim()
    }
    $config.UploadAsked = $true
    $asked = $true
  }

  if (-not $NoUpload) {
    $script:Upload.Repo = $config.UploadRepo
    $script:Upload.Token = $config.UploadToken
  }

  if ($asked) {
    try {
      Save-Config -Config $config
      Write-Host "Settings saved, you will not be asked again."
    } catch {
      Write-Warning "Settings could not be saved: $($_.Exception.Message)"
    }
  }
}

# Creates or replaces one file in the upload repository.
function Send-GitHubFile {
  param(
    [string]$RepoPath,
    [string]$Text
  )

  $upload = $script:Upload
  $uri = "https://api.github.com/repos/" + $upload.Repo + "/contents/" + $RepoPath
  $headers = @{ Authorization = "Bearer " + $upload.Token; Accept = "application/vnd.github+json" }
  $body = @{
    message = "log " + $RepoPath
    content = [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($Text))
  }

  try {
    [void](Invoke-RestMethod -Method Put -Uri $uri -Headers $headers -Body (ConvertTo-Json $body) -ContentType "application/json" -TimeoutSec 30 -UseBasicParsing)
  } catch {
    $status = Get-HttpStatusCode $_
    if ($status -ne 422 -and $status -ne 409) {
      throw
    }
    # The file is already there: replace it.
    $existing = Invoke-RestMethod -Method Get -Uri $uri -Headers $headers -TimeoutSec 30 -UseBasicParsing
    $body["sha"] = [string]$existing.sha
    [void](Invoke-RestMethod -Method Put -Uri $uri -Headers $headers -Body (ConvertTo-Json $body) -ContentType "application/json" -TimeoutSec 30 -UseBasicParsing)
  }
}

# Uploads the CSV rows written since the last upload as new numbered part files,
# plus the current summary and error log. Never stops the logging.
function Send-LogUploads {
  $upload = $script:Upload
  if ($upload.Token -eq "" -or $upload.Repo -eq "") {
    return $true
  }

  $prefix = $upload.RunName + "/"
  $maxLines = 5000
  try {
    foreach ($file in @(Get-ChildItem -LiteralPath $OutDir -Filter "*.csv" | Sort-Object Name)) {
      $lines = [System.IO.File]::ReadAllLines($file.FullName)
      $sent = 1
      if ($upload.SentLines.ContainsKey($file.Name)) {
        $sent = $upload.SentLines[$file.Name]
      }
      while ($lines.Count -gt $sent) {
        $last = [Math]::Min($lines.Count, $sent + $maxLines) - 1
        $part = 1
        if ($upload.Parts.ContainsKey($file.Name)) {
          $part = $upload.Parts[$file.Name] + 1
        }
        $chunk = @($lines[0]) + @($lines[$sent..$last])
        $name = "{0}{1}.part{2:D4}.csv" -f $prefix, [System.IO.Path]::GetFileNameWithoutExtension($file.Name), $part
        Send-GitHubFile -RepoPath $name -Text (($chunk -join "`n") + "`n")
        $sent = $last + 1
        $upload.SentLines[$file.Name] = $sent
        $upload.Parts[$file.Name] = $part
      }
    }

    if ($script:LastAdvancedText -ne "") {
      try {
        [System.IO.File]::WriteAllText($MoreBatteryInfoFile, "Read at " + (Get-TimestampText) + "`r`n" + ($script:LastAdvancedText -replace "`n", "`r`n") + "`r`n")
      } catch {
      }
    }

    foreach ($name in @("summary.txt", "more_battery_info.txt", "cellmonitor_errors.log")) {
      $path = Join-Path $OutDir $name
      if (Test-Path -LiteralPath $path) {
        Send-GitHubFile -RepoPath ($prefix + $name) -Text ([System.IO.File]::ReadAllText($path))
      }
    }

    Clear-ErrorLine "UPLOAD_ERROR"
    Write-Host ("{0}  uploaded to https://github.com/{1}/tree/HEAD/{2}" -f (Get-Date).ToString("HH:mm:ss"), $upload.Repo, $upload.RunName)
    return $true
  } catch {
    $message = $_.Exception.Message
    $status = Get-HttpStatusCode $_
    if ($status -eq 401 -or $status -eq 403 -or $status -eq 404) {
      $message = "GitHub refused the token or repository $($upload.Repo) (HTTP $status). Run Start-BatteryLog.cmd -Reconfigure to enter a new token."
    }
    Write-ErrorLine "UPLOAD_ERROR" $message
    return $false
  }
}

# Keeps Windows from going to sleep while logging. Closing a laptop lid still sleeps.
function Set-KeepAwake {
  param([bool]$On)

  try {
    if (-not ("BatteryLog.Power" -as [type])) {
      Add-Type -Namespace BatteryLog -Name Power -MemberDefinition '[DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint esFlags);'
    }
    $flags = if ($On) { [uint32]2147483649 } else { [uint32]2147483648 }
    [void][BatteryLog.Power]::SetThreadExecutionState($flags)
  } catch {
  }
}

function ConvertTo-CsvField {
  param($Value)

  if ($null -eq $Value) {
    return '""'
  }
  if ($Value -is [double] -or $Value -is [single] -or $Value -is [decimal]) {
    $text = ([double]$Value).ToString("0.####", [System.Globalization.CultureInfo]::InvariantCulture)
  } else {
    $text = [string]$Value
  }
  return '"' + $text.Replace('"', '""') + '"'
}

# Appends one row. A changed column set starts a new numbered file, and rows
# wait in memory while the file is locked (for example open in Excel).
function Write-CsvRow {
  param(
    [string]$BasePath,
    [System.Collections.IDictionary]$Row
  )

  $header = (@($Row.Keys) | ForEach-Object { '"' + $_ + '"' }) -join ","
  $line = (@($Row.Values) | ForEach-Object { ConvertTo-CsvField $_ }) -join ","

  $state = $script:CsvState[$BasePath]
  if ($null -eq $state) {
    $state = @{ Path = $BasePath; Header = ""; Index = 1; Pending = New-Object System.Collections.Generic.List[object] }
    $script:CsvState[$BasePath] = $state
    if (Test-Path -LiteralPath $BasePath) {
      $first = Get-Content -LiteralPath $BasePath -TotalCount 1 -Encoding UTF8
      if ($null -ne $first) {
        $state.Header = ([string]$first).TrimStart([char]0xFEFF)
      }
    }
  }

  if ($state.Header -ne $header) {
    if ($state.Header -ne "") {
      $state.Index++
      $directory = [System.IO.Path]::GetDirectoryName($BasePath)
      $name = [System.IO.Path]::GetFileNameWithoutExtension($BasePath)
      $state.Path = Join-Path $directory ("{0}_{1}.csv" -f $name, $state.Index)
    }
    $state.Header = $header
    $state.Pending.Add(@($state.Path, $header))
  }
  $state.Pending.Add(@($state.Path, $line))

  $encoding = New-Object System.Text.UTF8Encoding($true)
  try {
    while ($state.Pending.Count -gt 0) {
      $item = $state.Pending[0]
      [System.IO.File]::AppendAllText([string]$item[0], [string]$item[1] + "`r`n", $encoding)
      $state.Pending.RemoveAt(0)
    }
    Clear-ErrorLine "FILE_LOCKED"
  } catch {
    Write-ErrorLine "FILE_LOCKED" "Cannot write $($state.Path), close it in Excel. $($state.Pending.Count) rows are waiting in memory."
    while ($state.Pending.Count -gt 20000) {
      $state.Pending.RemoveAt(0)
    }
  }
}

function Get-BoardUrl {
  param([string]$Path)

  $builder = [System.UriBuilder]::new($Url)
  $builder.Path = $Path
  $builder.Query = ""
  $builder.Fragment = ""
  return $builder.Uri.AbsoluteUri
}

function Get-MainPageUrl {
  if ($MainUrl -ne "") {
    return $MainUrl
  }

  $builder = [System.UriBuilder]::new($Url)
  $builder.Path = "/"
  $builder.Query = ""
  $builder.Fragment = ""
  return $builder.Uri.AbsoluteUri
}

function Get-CanLogPageUrl {
  if ($CanLogUrl -ne "") {
    return $CanLogUrl
  }

  $builder = [System.UriBuilder]::new($Url)
  $builder.Path = "/canlog"
  $builder.Query = ""
  $builder.Fragment = ""
  return $builder.Uri.AbsoluteUri
}

function Get-PageContent {
  param(
    [string]$Url,
    [string]$InputFile,
    [int]$Attempts = 3
  )

  if ($InputFile -ne "") {
    return Get-Content -Raw -Path $InputFile
  }

  $lastError = $null
  for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
    try {
      $request = @{ Uri = $Url; UseBasicParsing = $true; TimeoutSec = 15 }
      if ($script:AuthHeader -ne "") {
        $request["Headers"] = @{ Authorization = $script:AuthHeader }
      }
      $response = Invoke-WebRequest @request
      $content = $response.Content
      if ($content -is [byte[]]) {
        return [System.Text.Encoding]::UTF8.GetString($content)
      }
      return [string]$content
    } catch {
      $lastError = $_
      $status = Get-HttpStatusCode $_
      if ($status -ge 400 -and $status -lt 500) {
        break
      }
      if ($attempt -lt $Attempts) {
        Start-Sleep -Milliseconds 700
      }
    }
  }
  throw $lastError
}

# Newer firmware serves the live part of the main page on /live; older has only /.
function Get-MainPageContent {
  param([int]$Attempts = 3)

  if ($MainInputFile -ne "" -or $MainUrl -ne "") {
    return Get-PageContent -Url (Get-MainPageUrl) -InputFile $MainInputFile -Attempts $Attempts
  }

  if ($script:UseLivePage) {
    try {
      return Get-PageContent -Url (Get-BoardUrl "/live") -InputFile "" -Attempts $Attempts
    } catch {
      if ((Get-HttpStatusCode $_) -ne 404) {
        throw
      }
      $script:UseLivePage = $false
    }
  }
  return Get-PageContent -Url (Get-MainPageUrl) -InputFile "" -Attempts $Attempts
}

# Newer firmware shows the RJXZS status line on the More Battery Info page.
function Get-AdvancedPageText {
  if ($Offline -or -not $script:UseAdvancedPage) {
    return ""
  }
  try {
    $html = Get-PageContent -Url (Get-BoardUrl "/advanced") -InputFile ""
    $text = Convert-HtmlToText -Html $html
    $script:LastAdvancedText = $text
    return $text
  } catch {
    if ((Get-HttpStatusCode $_) -eq 404) {
      $script:UseAdvancedPage = $false
    } else {
      Write-ErrorLine "ADVANCED_PAGE_ERROR" $_.Exception.Message
    }
    return ""
  }
}

function Convert-HtmlToText {
  param([string]$Html)

  $text = $Html -replace "(?is)<(script|style)\b.*?</\1>", " "
  $text = $text -replace "(?i)<br\s*/?>", "`n"
  $text = $text -replace "(?i)</h[1-6]>", "`n"
  $text = $text -replace "(?i)</div>", "`n"
  $text = $text -replace "<[^>]+>", " "
  $text = $text -replace "(?i)&percnt;", "%"
  $text = [System.Net.WebUtility]::HtmlDecode($text)
  $text = $text -replace "\u00a0", " "
  $text = $text -replace "[ \t]+", " "
  $text = $text -replace "\r", ""
  return $text.Trim()
}

function Get-NumberMatch {
  param(
    [string]$Text,
    [string]$Pattern
  )

  $match = [regex]::Match($Text, $Pattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
  if (-not $match.Success) {
    return $null
  }

  return [double]::Parse($match.Groups[1].Value, [System.Globalization.CultureInfo]::InvariantCulture)
}

function Get-TextMatch {
  param(
    [string]$Text,
    [string]$Pattern
  )

  $match = [regex]::Match($Text, $Pattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
  if (-not $match.Success) {
    return ""
  }

  return $match.Groups[1].Value.Trim()
}

function Get-JsArrayItems {
  param(
    [string]$Html,
    [string]$ArrayName
  )

  $pattern = "const\s+" + [regex]::Escape($ArrayName) + "\s*=\s*\[(.*?)\];"
  $match = [regex]::Match(
    $Html,
    $pattern,
    [System.Text.RegularExpressions.RegexOptions]::Singleline
  )

  if (-not $match.Success) {
    throw "Could not find JavaScript array '$ArrayName' in cellmonitor HTML"
  }

  return $match.Groups[1].Value -split "," |
    ForEach-Object { $_.Trim() } |
    Where-Object { $_ -ne "" }
}

function Convert-PowerToW {
  param(
    [Nullable[double]]$Value,
    [string]$Unit
  )

  if ($null -eq $Value) {
    return $null
  }

  if ($Unit -ieq "kW") {
    return [int]($Value * 1000)
  }

  return [int]$Value
}

# Reads the board's Events page once a minute and appends new or repeated
# events to board_events.csv. The page gives each event's age in milliseconds.
function Update-BoardEvents {
  if ($Offline) {
    return
  }
  $state = $script:BoardEvents
  $now = $script:Energy.Clock.Elapsed.TotalSeconds
  if ($now -lt $state.NextAt) {
    return
  }
  $state.NextAt = $now + 60

  try {
    $html = Get-PageContent -Url (Get-BoardUrl "/events") -InputFile "" -Attempts 1
    $polledAt = Get-Date
    $pattern = "<div class='event'[^>]*>\s*<div>([^<]*)</div>\s*<div>([^<]*)</div>\s*<div class='sec-ago'>(\d+)</div>\s*<div>([^<]*)</div>\s*<div>([^<]*)</div>\s*<div>(.*?)</div>"
    $found = @([regex]::Matches($html, $pattern, [System.Text.RegularExpressions.RegexOptions]::Singleline))
    for ($i = $found.Count - 1; $i -ge 0; $i--) {
      $groups = $found[$i].Groups
      $name = [System.Net.WebUtility]::HtmlDecode($groups[1].Value).Trim()
      $count = $groups[4].Value.Trim()
      if ($state.Seen.ContainsKey($name) -and $state.Seen[$name] -eq $count) {
        continue
      }
      $state.Seen[$name] = $count
      $level = [System.Net.WebUtility]::HtmlDecode($groups[2].Value).Trim()
      $message = [System.Net.WebUtility]::HtmlDecode(($groups[6].Value -replace "<[^>]+>", " ")).Trim()
      $ageMs = [double]$groups[3].Value
      $eventTime = $polledAt.AddMilliseconds(-$ageMs)
      Write-CsvRow -BasePath $BoardEventsCsv -Row ([ordered]@{
        seen_at = $polledAt.ToString("yyyy-MM-ddTHH:mm:sszzz")
        event_time = $eventTime.ToString("yyyy-MM-ddTHH:mm:sszzz")
        event = $name
        level = $level
        occurrences = $count
        data = $groups[5].Value.Trim()
        message = $message
      })
      if (-not $state.FirstPoll) {
        Write-Host ("{0}  board event: {1} ({2}) {3}" -f $polledAt.ToString("HH:mm:ss"), $name, $level, $message) -ForegroundColor Yellow
      }
    }
    $state.FirstPoll = $false
    Clear-ErrorLine "EVENTS_PAGE_ERROR"
  } catch {
    Write-ErrorLine "EVENTS_PAGE_ERROR" $_.Exception.Message
  }
}

function Get-CapacityKwh {
  param(
    [string]$Text,
    [string]$Label
  )

  $pattern = [regex]::Escape($Label) + ":\s*([-+]?\d+(?:\.\d+)?)\s*(kWh|Wh)"
  $value = Get-NumberMatch -Text $Text -Pattern $pattern
  if ($null -eq $value) {
    return $null
  }
  $unit = [regex]::Match($Text, $pattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase).Groups[2].Value
  if ($unit -ieq "Wh") {
    return [Math]::Round($value / 1000, 3)
  }
  return $value
}

function Set-RjxzsStatus {
  param(
    [pscustomobject]$Sample,
    [string]$Text
  )

  $Sample.RjxzsChargeMos = Get-TextMatch -Text $Text -Pattern "RJXZS BMS:\s*Charge MOS:\s*([^|\r\n]+)"
  $Sample.RjxzsDischargeMos = Get-TextMatch -Text $Text -Pattern "Discharge MOS:\s*([^|\r\n]+)"
  $Sample.RjxzsDefaultChannel = Get-TextMatch -Text $Text -Pattern "Default channel:\s*([^|\r\n]+)"
  $Sample.RjxzsLog = Get-TextMatch -Text $Text -Pattern "\|\s*Log:\s*([^\r\n]+)"
}

function Get-MainSample {
  param([string]$Html)

  $text = Convert-HtmlToText -Html $Html
  $socPct = Get-NumberMatch -Text $text -Pattern "SOC:\s*([-+]?\d+(?:\.\d+)?)\s*%"
  $totalCapacityKwh = Get-CapacityKwh -Text $text -Label "Total capacity"
  $remainingCapacityKwh = Get-CapacityKwh -Text $text -Label "Remaining capacity"
  $powerValue = Get-NumberMatch -Text $text -Pattern "Power:\s*([-+]?\d+(?:\.\d+)?)\s*(kW|W)"
  $powerUnit = Get-TextMatch -Text $text -Pattern "Power:\s*[-+]?\d+(?:\.\d+)?\s*(kW|W)"
  $maxChargeValue = Get-NumberMatch -Text $text -Pattern "Max charge power:\s*([-+]?\d+(?:\.\d+)?)\s*(kW|W)"
  $maxChargeUnit = Get-TextMatch -Text $text -Pattern "Max charge power:\s*[-+]?\d+(?:\.\d+)?\s*(kW|W)"
  $maxDischargeValue = Get-NumberMatch -Text $text -Pattern "Max discharge power:\s*([-+]?\d+(?:\.\d+)?)\s*(kW|W)"
  $maxDischargeUnit = Get-TextMatch -Text $text -Pattern "Max discharge power:\s*[-+]?\d+(?:\.\d+)?\s*(kW|W)"

  if ($null -eq $socPct -and $null -ne $remainingCapacityKwh -and $null -ne $totalCapacityKwh -and $totalCapacityKwh -gt 0) {
    $socPct = [Math]::Round(($remainingCapacityKwh / $totalCapacityKwh) * 100, 2)
  }

  $software = Get-TextMatch -Text $text -Pattern "Software:\s*([^\s]+)"
  if ($software -eq "") {
    $software = Get-TextMatch -Text $text -Pattern "(?m)^\s*(\S[^\r\n]*?)\s+running on\s"
  }
  $boardTemperatureC = Get-NumberMatch -Text $text -Pattern "Hardware:.*?@\s*([-+]?\d+(?:\.\d+)?)\s*[^0-9\r\n]*C"
  if ($null -eq $boardTemperatureC) {
    $boardTemperatureC = Get-NumberMatch -Text $text -Pattern "running on[^\r\n]*?@\s*([-+]?\d+(?:\.\d+)?)"
  }

  $sample = [pscustomobject]@{
    Software = $software
    BoardTemperatureC = $boardTemperatureC
    SocPct = $socPct
    SohPct = Get-NumberMatch -Text $text -Pattern "SOH:\s*([-+]?\d+(?:\.\d+)?)\s*%"
    VoltageV = Get-NumberMatch -Text $text -Pattern "Voltage:\s*([-+]?\d+(?:\.\d+)?)\s*V"
    CurrentA = Get-NumberMatch -Text $text -Pattern "Current:\s*([-+]?\d+(?:\.\d+)?)\s*A"
    PowerW = Convert-PowerToW -Value $powerValue -Unit $powerUnit
    TotalCapacityKwh = $totalCapacityKwh
    RemainingCapacityKwh = $remainingCapacityKwh
    MaxDischargePowerW = Convert-PowerToW -Value $maxDischargeValue -Unit $maxDischargeUnit
    MaxChargePowerW = Convert-PowerToW -Value $maxChargeValue -Unit $maxChargeUnit
    MaxDischargeCurrentA = Get-NumberMatch -Text $text -Pattern "Max discharge current:\s*([-+]?\d+(?:\.\d+)?)\s*A"
    MaxChargeCurrentA = Get-NumberMatch -Text $text -Pattern "Max charge current:\s*([-+]?\d+(?:\.\d+)?)\s*A"
    TemperatureMinC = Get-NumberMatch -Text $text -Pattern "Temperature min/max:\s*([-+]?\d+(?:\.\d+)?)\s*[^/\r\n]*C"
    TemperatureMaxC = Get-NumberMatch -Text $text -Pattern "Temperature min/max:\s*[-+]?\d+(?:\.\d+)?\s*[^/\r\n]*C\s*/\s*([-+]?\d+(?:\.\d+)?)\s*[^0-9\r\n]*C"
    BatteryState = Get-TextMatch -Text $text -Pattern "(Battery (?:idle|charging[^\r\n]*|discharging[^\r\n]*))"
    SystemStatus = Get-TextMatch -Text $text -Pattern "System status:\s*([^\r\n]+)"
    PowerStatus = Get-TextMatch -Text $text -Pattern "Power status:\s*([^\r\n]+)"
    RjxzsChargeMos = ""
    RjxzsDischargeMos = ""
    RjxzsDefaultChannel = ""
    RjxzsLog = ""
  }

  Set-RjxzsStatus -Sample $sample -Text $text
  if ($sample.RjxzsChargeMos -eq "") {
    $advancedText = Get-AdvancedPageText
    if ($advancedText -ne "") {
      Set-RjxzsStatus -Sample $sample -Text $advancedText
      if ($sample.RjxzsChargeMos -eq "") {
        $script:UseAdvancedPage = $false
      }
    }
  }

  if ($null -eq $sample.VoltageV -and $null -eq $sample.CurrentA -and $null -eq $sample.SocPct) {
    throw "Main page has no battery values"
  }
  return $sample
}

# Power from voltage x current: the page rounds its own figure to 100 W above 1 kW.
function Get-SamplePowerW {
  param([pscustomobject]$MainSample)

  if ($null -eq $MainSample) {
    return $null
  }
  if ($null -ne $MainSample.VoltageV -and $null -ne $MainSample.CurrentA) {
    return [Math]::Round($MainSample.VoltageV * $MainSample.CurrentA, 1)
  }
  if ($null -ne $MainSample.PowerW) {
    return [double]$MainSample.PowerW
  }
  return $null
}

# Negative current and power mean discharge. Gaps longer than a few intervals are not counted.
function Update-Energy {
  param([pscustomobject]$MainSample)

  $energy = $script:Energy
  $powerW = Get-SamplePowerW $MainSample
  if ($null -eq $powerW) {
    return
  }
  $currentA = $MainSample.CurrentA
  $now = $energy.Clock.Elapsed.TotalSeconds

  if ($null -ne $energy.LastAt) {
    $seconds = $now - $energy.LastAt
    $maxGap = [Math]::Max(3 * $IntervalSeconds, 120)
    if ($seconds -gt 0 -and $seconds -le $maxGap) {
      $wh = (($powerW + $energy.LastPowerW) / 2) * $seconds / 3600
      if ($wh -lt 0) { $energy.DischargedWh -= $wh } else { $energy.ChargedWh += $wh }
      if ($null -ne $currentA -and $null -ne $energy.LastCurrentA) {
        $ah = (($currentA + $energy.LastCurrentA) / 2) * $seconds / 3600
        if ($ah -lt 0) { $energy.DischargedAh -= $ah } else { $energy.ChargedAh += $ah }
      }
      $energy.MeasuredSeconds += $seconds
    } elseif ($seconds -gt $maxGap) {
      $energy.GapSeconds += $seconds
    }
  }

  $energy.LastAt = $now
  $energy.LastPowerW = $powerW
  $energy.LastCurrentA = $currentA
}

function Format-Duration {
  param([double]$Seconds)

  $span = [TimeSpan]::FromSeconds([Math]::Round($Seconds))
  return "{0:00}:{1:00}:{2:00}" -f [Math]::Floor($span.TotalHours), $span.Minutes, $span.Seconds
}

function Get-SummaryText {
  $energy = $script:Energy
  $stats = $script:Stats
  $lines = @()
  $lines += "Battery log summary"
  $lines += "Folder:            $OutDir"
  $lines += "Started:           " + $stats.StartedAt.ToString("yyyy-MM-dd HH:mm:ss")
  if ($null -ne $stats.LastSampleAt) {
    $lines += "Last sample:       " + $stats.LastSampleAt.ToString("yyyy-MM-dd HH:mm:ss")
  }
  $lines += "Samples:           $($stats.SamplesOk) ok, $($stats.SamplesFailed) failed"
  $lines += "Time measured:     " + (Format-Duration $energy.MeasuredSeconds) + "  (not measured, gaps: " + (Format-Duration $energy.GapSeconds) + ")"
  $lines += ""
  $lines += ("Discharged (used): {0:0.000} kWh   {1:0.00} Ah" -f ($energy.DischargedWh / 1000), $energy.DischargedAh)
  $lines += ("Charged:           {0:0.000} kWh   {1:0.00} Ah" -f ($energy.ChargedWh / 1000), $energy.ChargedAh)
  $lines += ("Net (charged - used): {0:0.000} kWh" -f (($energy.ChargedWh - $energy.DischargedWh) / 1000))
  if ($energy.MeasuredSeconds -gt 0) {
    $hours = $energy.MeasuredSeconds / 3600
    $lines += ("Average discharge: {0:0} W   average charge: {1:0} W" -f ($energy.DischargedWh / $hours), ($energy.ChargedWh / $hours))
  }
  if ($null -ne $stats.FirstRemainingKwh -and $null -ne $stats.LastRemainingKwh) {
    $lines += ("BMS remaining capacity: {0:0.0} -> {1:0.0} kWh (change {2:0.0} kWh)" -f $stats.FirstRemainingKwh, $stats.LastRemainingKwh, ($stats.LastRemainingKwh - $stats.FirstRemainingKwh))
  }
  if ($null -ne $stats.FirstSocPct -and $null -ne $stats.LastSocPct) {
    $lines += ("SOC: {0:0.##} % -> {1:0.##} %" -f $stats.FirstSocPct, $stats.LastSocPct)
  }
  return ($lines -join "`r`n") + "`r`n"
}

function Write-Summary {
  try {
    [System.IO.File]::WriteAllText($SummaryFile, (Get-SummaryText))
  } catch {
  }
}

function Get-CleanText {
  param([object]$Value)

  if ($null -eq $Value) {
    return ""
  }

  return ([string]$Value).Trim()
}

function Test-MosOpen {
  param([string]$MosStatus)

  return (Get-CleanText $MosStatus).ToUpperInvariant() -eq "OFF"
}

function Get-RecoveryObservation {
  param(
    [pscustomobject]$CellSample,
    [pscustomobject]$MainSample,
    [pscustomobject]$RjxzsCanStatus
  )

  if ($null -eq $MainSample) {
    return "main_page_unavailable"
  }

  $chargeMos = Get-CleanText $MainSample.RjxzsChargeMos
  $dischargeMos = Get-CleanText $MainSample.RjxzsDischargeMos
  if ($chargeMos -eq "" -and $null -ne $RjxzsCanStatus) {
    $chargeMos = Get-CleanText $RjxzsCanStatus.ChargeMos
  }
  if ($dischargeMos -eq "" -and $null -ne $RjxzsCanStatus) {
    $dischargeMos = Get-CleanText $RjxzsCanStatus.DischargeMos
  }

  $chargeOpen = Test-MosOpen $chargeMos
  $dischargeOpen = Test-MosOpen $dischargeMos
  if (-not $chargeOpen -and -not $dischargeOpen) {
    return "mos_closed"
  }

  $blocks = @()
  $rjxzsLog = Get-CleanText $MainSample.RjxzsLog
  if ($rjxzsLog -eq "" -and $null -ne $RjxzsCanStatus) {
    $rjxzsLog = Get-CleanText $RjxzsCanStatus.HistoricalLog
  }
  $systemStatus = Get-CleanText $MainSample.SystemStatus
  $activeProtections = if ($null -ne $RjxzsCanStatus) { Get-CleanText $RjxzsCanStatus.ActiveProtections } else { "" }

  if ($activeProtections -ne "" -and $activeProtections -ne "None") {
    $blocks += "active_protection=$activeProtections"
  }

  if ($rjxzsLog -ne "" -and $rjxzsLog -ne "None") {
    $blocks += "rjxzs_log=$rjxzsLog"
  }

  if ($systemStatus -ne "" -and $systemStatus -ne "OK") {
    $blocks += "system_status=$systemStatus"
  }

  if ($CellSample.DeltaMv -gt 100) {
    $blocks += "cell_delta_gt_100mV"
  }

  if ($blocks.Count -eq 0) {
    return "mos_open_no_visible_block"
  }

  return $blocks -join ";"
}

function Write-EventIfNeeded {
  param(
    [pscustomobject]$CellSample,
    [pscustomobject]$MainSample,
    [pscustomobject]$RjxzsCanStatus
  )

  if ($null -eq $MainSample) {
    return
  }

  $chargeMos = Get-CleanText $MainSample.RjxzsChargeMos
  $dischargeMos = Get-CleanText $MainSample.RjxzsDischargeMos
  $defaultChannel = Get-CleanText $MainSample.RjxzsDefaultChannel
  $rjxzsLog = Get-CleanText $MainSample.RjxzsLog
  if ($chargeMos -eq "" -and $null -ne $RjxzsCanStatus) {
    $chargeMos = Get-CleanText $RjxzsCanStatus.ChargeMos
  }
  if ($dischargeMos -eq "" -and $null -ne $RjxzsCanStatus) {
    $dischargeMos = Get-CleanText $RjxzsCanStatus.DischargeMos
  }
  if ($defaultChannel -eq "" -and $null -ne $RjxzsCanStatus) {
    $defaultChannel = Get-CleanText $RjxzsCanStatus.DefaultChannel
  }
  if ($rjxzsLog -eq "" -and $null -ne $RjxzsCanStatus) {
    $rjxzsLog = Get-CleanText $RjxzsCanStatus.HistoricalLog
  }
  $systemStatus = Get-CleanText $MainSample.SystemStatus
  $powerStatus = Get-CleanText $MainSample.PowerStatus
  $batteryState = Get-CleanText $MainSample.BatteryState
  $activeStatusHex = if ($null -ne $RjxzsCanStatus) { Get-CleanText $RjxzsCanStatus.StatusAccountingHex } else { "" }
  $activeProtections = if ($null -ne $RjxzsCanStatus) { Get-CleanText $RjxzsCanStatus.ActiveProtections } else { "" }
  $eventKey = "$chargeMos|$dischargeMos|$defaultChannel|$rjxzsLog|$systemStatus|$powerStatus|$batteryState|$activeStatusHex|$activeProtections"

  $chargeOpen = Test-MosOpen $chargeMos
  $dischargeOpen = Test-MosOpen $dischargeMos
  $mosOpen = $chargeOpen -or $dischargeOpen
  $now = Get-Date
  $reasons = @()

  if ($script:LastEventKey -eq "") {
    $reasons += "first_sample"
  } elseif ($eventKey -ne $script:LastEventKey) {
    $reasons += "state_change"
  }

  if ($mosOpen) {
    $reasons += "mos_open"
    if ($reasons.Count -eq 1 -and $null -ne $script:LastOpenMosEventAt -and
        ($now - $script:LastOpenMosEventAt).TotalMinutes -ge 15) {
      $reasons += "mos_open_15min"
    }
  }

  if ($rjxzsLog -ne "" -and $rjxzsLog -ne "None") {
    $reasons += "rjxzs_log"
  }

  if ($activeProtections -ne "" -and $activeProtections -ne "None") {
    $reasons += "active_protection"
  }

  if ($systemStatus -ne "" -and $systemStatus -ne "OK") {
    $reasons += "system_not_ok"
  }

  if ($reasons.Count -eq 0) {
    $script:LastEventKey = $eventKey
    return
  }

  Write-CsvRow -BasePath $EventsCsv -Row ([ordered]@{
    timestamp = $CellSample.Timestamp
    reason = ($reasons | Select-Object -Unique) -join ";"
    recovery_observation = Get-RecoveryObservation -CellSample $CellSample -MainSample $MainSample -RjxzsCanStatus $RjxzsCanStatus
    rjxzs_charge_mos = $chargeMos
    rjxzs_discharge_mos = $dischargeMos
    rjxzs_default_channel = $defaultChannel
    rjxzs_log = $rjxzsLog
    active_status_hex = $activeStatusHex
    active_protections = $activeProtections
    active_channel_status_bit = if ($null -ne $RjxzsCanStatus) { $RjxzsCanStatus.ChannelStatusBit } else { "" }
    active_current_polarity = if ($null -ne $RjxzsCanStatus) { $RjxzsCanStatus.CurrentPolarity } else { "" }
    system_status = $systemStatus
    power_status = $powerStatus
    battery_state = $batteryState
    current_a = $MainSample.CurrentA
    voltage_v = $MainSample.VoltageV
    power_w = $MainSample.PowerW
    soc_pct = $MainSample.SocPct
    min_mv = $CellSample.MinMv
    max_mv = $CellSample.MaxMv
    delta_mv = $CellSample.DeltaMv
    min_cell = $CellSample.MinCell
    max_cell = $CellSample.MaxCell
    temperature_min_c = $MainSample.TemperatureMinC
    temperature_max_c = $MainSample.TemperatureMaxC
  })

  $script:LastEventKey = $eventKey
  if ($mosOpen) {
    $script:LastOpenMosEventAt = $now
  } else {
    $script:LastOpenMosEventAt = $null
  }
}

function Get-ActiveProtectionText {
  param([int]$StatusAccounting)

  $items = @()
  if (($StatusAccounting -band 0x001) -ne 0) { $items += "Over temperature" }
  if (($StatusAccounting -band 0x002) -ne 0) { $items += "Overcharge" }
  if (($StatusAccounting -band 0x004) -ne 0) { $items += "Battery string error" }
  if (($StatusAccounting -band 0x008) -ne 0) { $items += "Overcurrent" }
  if (($StatusAccounting -band 0x010) -ne 0) { $items += "Overdischarge" }

  if ($items.Count -eq 0) {
    return "None"
  }

  return $items -join ";"
}

function Get-RjxzsHistoricalLogText {
  param([int]$Code)

  switch ($Code) {
    0x00 { return "None" }
    0x01 { return "Overcurrent protection" }
    0x02 { return "Overdischarge protection" }
    0x03 { return "Overcharge protection" }
    0x04 { return "Over temperature protection" }
    0x05 { return "Battery string error protection" }
    0x06 { return "Damaged charging relay" }
    0x07 { return "Damaged discharge relay" }
    0x08 { return "Low voltage power outage protection" }
    0x09 { return "Voltage difference protection" }
    0x0A { return "Low temperature protection" }
    default { return "Unknown log code" }
  }
}

function Get-RjxzsDefaultChannelText {
  param([int]$Code)

  switch ($Code) {
    0x01 { return "ON after power-on" }
    0x02 { return "OFF after power-on" }
    default { return "Unknown" }
  }
}

function Test-RjxzsChargeAllowed {
  param([object]$MosStatus)

  if ($null -eq $MosStatus) {
    return $null
  }

  return (([int]$MosStatus -band 0x02) -ne 0)
}

function Test-RjxzsDischargeAllowed {
  param([object]$MosStatus)

  if ($null -eq $MosStatus) {
    return $null
  }

  return (([int]$MosStatus -band 0x01) -ne 0)
}

function Get-RjxzsMosText {
  param([object]$Allowed)

  if ($null -eq $Allowed) {
    return ""
  }

  if ($Allowed) {
    return "ON"
  }

  return "OFF"
}

function Get-RjxzsCanStatusSample {
  param(
    [string]$Html,
    [string]$Timestamp
  )

  $text = Convert-HtmlToText -Html $Html
  $matches = [regex]::Matches(
    $text,
    "(?im)\bRX\d+\s+F5\s+\[(\d+)\]\s+((?:[0-9A-F]{2}\s*){8})"
  )

  $statusBytes = $null
  $mosBytes = $null
  $logBytes = $null
  $defaultChannelBytes = $null
  foreach ($match in $matches) {
    $bytes = @($match.Groups[2].Value -split "\s+" | Where-Object { $_ -ne "" })
    if ($bytes.Count -ge 8 -and $bytes[0].ToUpperInvariant() -eq "06") {
      $statusBytes = $bytes
    } elseif ($bytes.Count -ge 8 -and $bytes[0].ToUpperInvariant() -eq "51") {
      $mosBytes = $bytes
    } elseif ($bytes.Count -ge 8 -and $bytes[0].ToUpperInvariant() -eq "53") {
      $logBytes = $bytes
    } elseif ($bytes.Count -ge 8 -and $bytes[0].ToUpperInvariant() -eq "54") {
      $defaultChannelBytes = $bytes
    }
  }

  if ($null -eq $statusBytes -and $null -eq $mosBytes -and $null -eq $logBytes -and $null -eq $defaultChannelBytes) {
    return $null
  }

  $statusValues = if ($null -ne $statusBytes) { @($statusBytes | ForEach-Object { [Convert]::ToInt32($_, 16) }) } else { $null }
  $mosValues = if ($null -ne $mosBytes) { @($mosBytes | ForEach-Object { [Convert]::ToInt32($_, 16) }) } else { $null }
  $logValues = if ($null -ne $logBytes) { @($logBytes | ForEach-Object { [Convert]::ToInt32($_, 16) }) } else { $null }
  $defaultChannelValues = if ($null -ne $defaultChannelBytes) { @($defaultChannelBytes | ForEach-Object { [Convert]::ToInt32($_, 16) }) } else { $null }
  $hostTemperatureRaw = if ($null -ne $statusValues) { ($statusValues[1] -shl 8) -bor $statusValues[2] } else { $null }
  $statusAccounting = if ($null -ne $statusValues) { ($statusValues[3] -shl 8) -bor $statusValues[4] } else { $null }
  $equalizationStartingVoltage = if ($null -ne $statusValues) { ($statusValues[5] -shl 8) -bor $statusValues[6] } else { $null }
  $mosStatus = if ($null -ne $mosValues) { $mosValues[7] } else { $null }
  $historicalLogCode = if ($null -ne $logValues) { $logValues[7] } else { $null }
  $defaultChannelCode = if ($null -ne $defaultChannelValues) { $defaultChannelValues[7] } else { $null }
  $chargeAllowed = Test-RjxzsChargeAllowed -MosStatus $mosStatus
  $dischargeAllowed = Test-RjxzsDischargeAllowed -MosStatus $mosStatus

  return [pscustomobject]@{
    Timestamp = $Timestamp
    SourceUrl = Get-CanLogPageUrl
    StatusFrameSeen = ($null -ne $statusBytes)
    MosFrameSeen = ($null -ne $mosBytes)
    HistoricalLogFrameSeen = ($null -ne $logBytes)
    DefaultChannelFrameSeen = ($null -ne $defaultChannelBytes)
    RawFrame = if ($null -ne $statusBytes) { ($statusBytes -join " ") } else { "" }
    MosRawFrame = if ($null -ne $mosBytes) { ($mosBytes -join " ") } else { "" }
    HistoricalLogRawFrame = if ($null -ne $logBytes) { ($logBytes -join " ") } else { "" }
    DefaultChannelRawFrame = if ($null -ne $defaultChannelBytes) { ($defaultChannelBytes -join " ") } else { "" }
    HostTemperatureRaw = $hostTemperatureRaw
    StatusAccounting = $statusAccounting
    StatusAccountingHex = if ($null -ne $statusAccounting) { "0x{0:X4}" -f $statusAccounting } else { "" }
    HostTemperatureBelowZero = if ($null -ne $statusAccounting) { (($statusAccounting -band 0x100) -ne 0) } else { "" }
    ChannelStatusBit = if ($null -ne $statusAccounting) { (($statusAccounting -band 0x080) -ne 0) } else { "" }
    CurrentPolarity = if ($null -ne $statusAccounting) { if (($statusAccounting -band 0x040) -ne 0) { "charge" } else { "discharge" } } else { "" }
    Balancing = if ($null -ne $statusAccounting) { (($statusAccounting -band 0x020) -ne 0) } else { "" }
    Overdischarge = if ($null -ne $statusAccounting) { (($statusAccounting -band 0x010) -ne 0) } else { "" }
    Overcurrent = if ($null -ne $statusAccounting) { (($statusAccounting -band 0x008) -ne 0) } else { "" }
    BatteryStringError = if ($null -ne $statusAccounting) { (($statusAccounting -band 0x004) -ne 0) } else { "" }
    Overcharge = if ($null -ne $statusAccounting) { (($statusAccounting -band 0x002) -ne 0) } else { "" }
    Overtemperature = if ($null -ne $statusAccounting) { (($statusAccounting -band 0x001) -ne 0) } else { "" }
    ActiveProtections = if ($null -ne $statusAccounting) { Get-ActiveProtectionText -StatusAccounting $statusAccounting } else { "" }
    MosStatusHex = if ($null -ne $mosStatus) { "0x{0:X2}" -f $mosStatus } else { "" }
    ChargeAllowed = $chargeAllowed
    DischargeAllowed = $dischargeAllowed
    ChargeMos = Get-RjxzsMosText -Allowed $chargeAllowed
    DischargeMos = Get-RjxzsMosText -Allowed $dischargeAllowed
    HistoricalLogCodeHex = if ($null -ne $historicalLogCode) { "0x{0:X2}" -f $historicalLogCode } else { "" }
    HistoricalLog = if ($null -ne $historicalLogCode) { Get-RjxzsHistoricalLogText -Code $historicalLogCode } else { "" }
    DefaultChannelCodeHex = if ($null -ne $defaultChannelCode) { "0x{0:X2}" -f $defaultChannelCode } else { "" }
    DefaultChannel = if ($null -ne $defaultChannelCode) { Get-RjxzsDefaultChannelText -Code $defaultChannelCode } else { "" }
    EqualizationStartingVoltageMv = $equalizationStartingVoltage
  }
}

function Write-RjxzsCanStatus {
  param([pscustomobject]$RjxzsCanStatus)

  if ($null -eq $RjxzsCanStatus) {
    return
  }

  Write-CsvRow -BasePath $RjxzsCanCsv -Row ([ordered]@{
    timestamp = $RjxzsCanStatus.Timestamp
    source_url = $RjxzsCanStatus.SourceUrl
    status_frame_seen = $RjxzsCanStatus.StatusFrameSeen
    mos_frame_seen = $RjxzsCanStatus.MosFrameSeen
    historical_log_frame_seen = $RjxzsCanStatus.HistoricalLogFrameSeen
    default_channel_frame_seen = $RjxzsCanStatus.DefaultChannelFrameSeen
    raw_frame = $RjxzsCanStatus.RawFrame
    mos_raw_frame = $RjxzsCanStatus.MosRawFrame
    historical_log_raw_frame = $RjxzsCanStatus.HistoricalLogRawFrame
    default_channel_raw_frame = $RjxzsCanStatus.DefaultChannelRawFrame
    host_temperature_raw = $RjxzsCanStatus.HostTemperatureRaw
    status_accounting_hex = $RjxzsCanStatus.StatusAccountingHex
    active_protections = $RjxzsCanStatus.ActiveProtections
    mos_status_hex = $RjxzsCanStatus.MosStatusHex
    charge_allowed = $RjxzsCanStatus.ChargeAllowed
    discharge_allowed = $RjxzsCanStatus.DischargeAllowed
    charge_mos = $RjxzsCanStatus.ChargeMos
    discharge_mos = $RjxzsCanStatus.DischargeMos
    historical_log_code_hex = $RjxzsCanStatus.HistoricalLogCodeHex
    historical_log = $RjxzsCanStatus.HistoricalLog
    default_channel_code_hex = $RjxzsCanStatus.DefaultChannelCodeHex
    default_channel = $RjxzsCanStatus.DefaultChannel
    host_temperature_below_zero = $RjxzsCanStatus.HostTemperatureBelowZero
    channel_status_bit = $RjxzsCanStatus.ChannelStatusBit
    current_polarity = $RjxzsCanStatus.CurrentPolarity
    balancing = $RjxzsCanStatus.Balancing
    overdischarge = $RjxzsCanStatus.Overdischarge
    overcurrent = $RjxzsCanStatus.Overcurrent
    battery_string_error = $RjxzsCanStatus.BatteryStringError
    overcharge = $RjxzsCanStatus.Overcharge
    overtemperature = $RjxzsCanStatus.Overtemperature
    equalization_starting_voltage_mv = $RjxzsCanStatus.EqualizationStartingVoltageMv
  })
}

# Newer firmware: JSON {"d":[mV...],"b":[0/1...]}, alone or as J={...} in the page.
# Older firmware: "const data = [...]" and "const balancing = [...]" in the page.
function Get-CellmonitorSample {
  param([string]$Html)

  $json = ""
  $trimmed = $Html.TrimStart()
  if ($trimmed.StartsWith("{")) {
    $json = $trimmed
  } else {
    $match = [regex]::Match($Html, "J=(\{.*?\});", [System.Text.RegularExpressions.RegexOptions]::Singleline)
    if ($match.Success) {
      $json = $match.Groups[1].Value
    }
  }

  if ($json -ne "") {
    $parsed = ConvertFrom-Json -InputObject $json
    $voltages = @($parsed.d | ForEach-Object { [int]$_ })
    $balancing = @($parsed.b | ForEach-Object { [int]$_ -ne 0 })
  } else {
    $dataItems = Get-JsArrayItems -Html $Html -ArrayName "data"
    $balancingItems = Get-JsArrayItems -Html $Html -ArrayName "balancing"
    $voltages = @($dataItems | ForEach-Object { [int]$_ })
    $balancing = @($balancingItems | ForEach-Object { $_.ToLowerInvariant() -eq "true" })
  }

  if ($voltages.Count -eq 0) {
    throw "No cell voltages yet (BMS not sending?)"
  }

  $minMv = ($voltages | Measure-Object -Minimum).Minimum
  $maxMv = ($voltages | Measure-Object -Maximum).Maximum
  $minIndex = [array]::IndexOf($voltages, [int]$minMv)
  $maxIndex = [array]::IndexOf($voltages, [int]$maxMv)
  $balancingCells = @()

  for ($i = 0; $i -lt $balancing.Count; $i++) {
    if ($balancing[$i]) {
      $balancingCells += ($i + 1)
    }
  }

  return [pscustomobject]@{
    Timestamp = Get-TimestampText
    Voltages = $voltages
    CellCount = $voltages.Count
    MinMv = [int]$minMv
    MaxMv = [int]$maxMv
    DeltaMv = [int]($maxMv - $minMv)
    MinCell = $minIndex + 1
    MaxCell = $maxIndex + 1
    BalancingCells = ($balancingCells -join ";")
  }
}

function Get-EmptyCellSample {
  return [pscustomobject]@{
    Timestamp = Get-TimestampText
    Voltages = @()
    CellCount = 0
    MinMv = ""
    MaxMv = ""
    DeltaMv = ""
    MinCell = ""
    MaxCell = ""
    BalancingCells = ""
  }
}

function Write-Sample {
  param(
    [pscustomobject]$CellSample,
    [pscustomobject]$MainSample
  )

  if ($CellSample.CellCount -gt $script:CellColumns) {
    $script:CellColumns = $CellSample.CellCount
  }
  $cellColumns = $script:CellColumns
  $energy = $script:Energy

  $row = [ordered]@{
    timestamp = $CellSample.Timestamp
    current_a = if ($null -ne $MainSample) { $MainSample.CurrentA } else { "" }
    voltage_v = if ($null -ne $MainSample) { $MainSample.VoltageV } else { "" }
    power_w = if ($null -ne $MainSample) { $MainSample.PowerW } else { "" }
    power_calc_w = Get-SamplePowerW $MainSample
    energy_discharged_kwh = [Math]::Round($energy.DischargedWh / 1000, 4)
    energy_charged_kwh = [Math]::Round($energy.ChargedWh / 1000, 4)
    ah_discharged = [Math]::Round($energy.DischargedAh, 3)
    ah_charged = [Math]::Round($energy.ChargedAh, 3)
    soc_pct = if ($null -ne $MainSample) { $MainSample.SocPct } else { "" }
    soh_pct = if ($null -ne $MainSample) { $MainSample.SohPct } else { "" }
    remaining_capacity_kwh = if ($null -ne $MainSample) { $MainSample.RemainingCapacityKwh } else { "" }
    total_capacity_kwh = if ($null -ne $MainSample) { $MainSample.TotalCapacityKwh } else { "" }
    cell_count = $CellSample.CellCount
    min_mv = $CellSample.MinMv
    max_mv = $CellSample.MaxMv
    delta_mv = $CellSample.DeltaMv
    min_cell = $CellSample.MinCell
    max_cell = $CellSample.MaxCell
    balancing_cells = $CellSample.BalancingCells
    max_charge_current_a = if ($null -ne $MainSample) { $MainSample.MaxChargeCurrentA } else { "" }
    max_discharge_current_a = if ($null -ne $MainSample) { $MainSample.MaxDischargeCurrentA } else { "" }
    max_charge_power_w = if ($null -ne $MainSample) { $MainSample.MaxChargePowerW } else { "" }
    max_discharge_power_w = if ($null -ne $MainSample) { $MainSample.MaxDischargePowerW } else { "" }
    temperature_min_c = if ($null -ne $MainSample) { $MainSample.TemperatureMinC } else { "" }
    temperature_max_c = if ($null -ne $MainSample) { $MainSample.TemperatureMaxC } else { "" }
    board_temperature_c = if ($null -ne $MainSample) { $MainSample.BoardTemperatureC } else { "" }
    battery_state = if ($null -ne $MainSample) { $MainSample.BatteryState } else { "" }
    system_status = if ($null -ne $MainSample) { $MainSample.SystemStatus } else { "" }
    rjxzs_charge_mos = if ($null -ne $MainSample) { $MainSample.RjxzsChargeMos } else { "" }
    rjxzs_discharge_mos = if ($null -ne $MainSample) { $MainSample.RjxzsDischargeMos } else { "" }
    rjxzs_log = if ($null -ne $MainSample) { $MainSample.RjxzsLog } else { "" }
    software = if ($null -ne $MainSample) { $MainSample.Software } else { "" }
  }

  for ($cell = 1; $cell -le $cellColumns; $cell++) {
    $index = $cell - 1
    $row["cell_{0:D3}_mv" -f $cell] = if ($index -lt $CellSample.Voltages.Count) { $CellSample.Voltages[$index] } else { "" }
  }

  Write-CsvRow -BasePath $CompactCsv -Row $row
}

$script:CellColumns = if ($MaxCells -gt 0) { $MaxCells } else { 0 }

function Invoke-Sample {
  $timestamp = Get-TimestampText
  $cellSample = $null
  $mainSample = $null

  try {
    $cellHtml = Get-PageContent -Url $script:CellUrl -InputFile $InputFile
    $cellSample = Get-CellmonitorSample -Html $cellHtml
    Clear-ErrorLine "CELL_PAGE_ERROR"
  } catch {
    Write-ErrorLine "CELL_PAGE_ERROR" $_.Exception.Message
  }

  try {
    $mainSample = Get-MainSample -Html (Get-MainPageContent)
    Clear-ErrorLine "MAIN_PAGE_ERROR"
  } catch {
    $message = $_.Exception.Message
    if ((Get-HttpStatusCode $_) -eq 401) {
      $message = "The board refused the username or password. Close this window and delete $ConfigPath"
    }
    Write-ErrorLine "MAIN_PAGE_ERROR" $message
  }

  Update-BoardEvents

  if ($null -eq $cellSample -and $null -eq $mainSample) {
    $script:Stats.SamplesFailed++
    return
  }
  if ($null -eq $cellSample) {
    $cellSample = Get-EmptyCellSample
  }
  $cellSample.Timestamp = $timestamp

  $rjxzsCanStatus = $null
  if ($UseCanLog) {
    try {
      $canLogHtml = Get-PageContent -Url (Get-CanLogPageUrl) -InputFile $CanLogInputFile
      $rjxzsCanStatus = Get-RjxzsCanStatusSample -Html $canLogHtml -Timestamp $timestamp
      Write-RjxzsCanStatus -RjxzsCanStatus $rjxzsCanStatus
      Clear-ErrorLine "CAN_LOG_ERROR"
    } catch {
      Write-ErrorLine "CAN_LOG_ERROR" $_.Exception.Message
    }
  }

  Update-Energy -MainSample $mainSample
  $stats = $script:Stats
  $stats.SamplesOk++
  $stats.LastSampleAt = Get-Date
  if ($null -ne $mainSample) {
    if ($null -ne $mainSample.RemainingCapacityKwh) {
      if ($null -eq $stats.FirstRemainingKwh) { $stats.FirstRemainingKwh = $mainSample.RemainingCapacityKwh }
      $stats.LastRemainingKwh = $mainSample.RemainingCapacityKwh
    }
    if ($null -ne $mainSample.SocPct) {
      if ($null -eq $stats.FirstSocPct) { $stats.FirstSocPct = $mainSample.SocPct }
      $stats.LastSocPct = $mainSample.SocPct
    }
  }

  Write-Sample -CellSample $cellSample -MainSample $mainSample
  try {
    Write-EventIfNeeded -CellSample $cellSample -MainSample $mainSample -RjxzsCanStatus $rjxzsCanStatus
  } catch {
    Write-ErrorLine "EVENT_ERROR" $_.Exception.Message
  }
  Write-Summary

  $powerW = Get-SamplePowerW $mainSample
  $mainText = if ($null -ne $mainSample) {
    "{0,7} A {1,8} W  soc {2,5} %" -f $mainSample.CurrentA, $powerW, $mainSample.SocPct
  } else {
    "main page unavailable"
  }
  $cellText = if ($cellSample.CellCount -gt 0) {
    "cells {0}: {1}-{2} mV (delta {3})" -f $cellSample.CellCount, $cellSample.MinMv, $cellSample.MaxMv, $cellSample.DeltaMv
  } else {
    "cells unavailable"
  }
  $mosText = ""
  if ($null -ne $mainSample -and $mainSample.RjxzsChargeMos -ne "") {
    $mosText = "  mos C:{0}/D:{1}" -f $mainSample.RjxzsChargeMos, $mainSample.RjxzsDischargeMos
  }
  Write-Host ("{0}  {1}  used {2:0.000} kWh  charged {3:0.000} kWh  {4}{5}" -f `
    (Get-Date).ToString("HH:mm:ss"),
    $mainText,
    ($script:Energy.DischargedWh / 1000),
    ($script:Energy.ChargedWh / 1000),
    $cellText,
    $mosText)
}

try {
  if ($Offline) {
    $Url = "http://offline/cellmonitor"
    $script:CellUrl = $Url
  } else {
    Initialize-Connection
    $script:CellUrl = $Url + "?battery=1&data=1"
  }

  Set-KeepAwake $true
  Write-Host ""
  Write-Host "Logging $($script:CellUrl) every $IntervalSeconds seconds"
  Write-Host "Folder: $OutDir"
  Write-Host "Totals are also kept in summary.txt in that folder."
  if ($script:Upload.Token -ne "") {
    Write-Host "Upload: every $UploadMinutes minutes to https://github.com/$($script:Upload.Repo)/tree/HEAD/$($script:Upload.RunName)"
  } else {
    Write-Host "Upload: off"
  }
  Write-Host "Leave this window open. Close it or press Ctrl+C to stop."
  Write-Host ""

  $clock = [System.Diagnostics.Stopwatch]::StartNew()
  $tick = 0
  while ($true) {
    try {
      Invoke-Sample
    } catch {
      $script:Stats.SamplesFailed++
      Write-ErrorLine "ERROR" $_.Exception.Message
    }

    if ($Once) {
      break
    }

    if ($script:Upload.Token -ne "" -and $clock.Elapsed.TotalSeconds -ge $script:Upload.NextAt) {
      $uploaded = Send-LogUploads
      $delay = if ($uploaded) { $UploadMinutes * 60 } else { [Math]::Min($UploadMinutes * 60, 300) }
      $script:Upload.NextAt = $clock.Elapsed.TotalSeconds + $delay
    }

    $tick++
    $wait = ($tick * $IntervalSeconds) - $clock.Elapsed.TotalSeconds
    if ($wait -lt 0) {
      $tick = [int][Math]::Floor($clock.Elapsed.TotalSeconds / $IntervalSeconds) + 1
      $wait = ($tick * $IntervalSeconds) - $clock.Elapsed.TotalSeconds
    }
    if ($wait -gt 0) {
      Start-Sleep -Milliseconds ([int]($wait * 1000))
    }
  }
} catch {
  Write-Host ""
  Write-Host "Stopped by an error: $($_.Exception.Message)" -ForegroundColor Red
  try {
    [System.IO.File]::AppendAllText($ErrorLog, ("{0} FATAL {1}`r`n" -f (Get-TimestampText), $_.Exception.Message))
  } catch {
  }
} finally {
  Set-KeepAwake $false
  Write-Summary
  if (-not $Once) {
    [void](Send-LogUploads)
  }
  Write-Host ""
  Write-Host (Get-SummaryText)
}
