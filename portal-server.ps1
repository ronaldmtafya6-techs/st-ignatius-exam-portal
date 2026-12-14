$ErrorActionPreference = "Stop"

$script:RootPath = $PSScriptRoot
$script:ResetChallenge = $null
$script:LastCodeRequestByClient = @{}
$script:Utf8 = [System.Text.UTF8Encoding]::new($false)

$envFile = Join-Path $script:RootPath ".env"
if (Test-Path $envFile) {
  foreach ($line in Get-Content $envFile) {
    if ($line -match '^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*?)\s*$') {
      $name = $matches[1]
      $value = $matches[2].Trim()
      if ($value.Length -ge 2 -and
          (($value.StartsWith('"') -and $value.EndsWith('"')) -or
           ($value.StartsWith("'") -and $value.EndsWith("'")))) {
        $value = $value.Substring(1, $value.Length - 2)
      }
      [Environment]::SetEnvironmentVariable($name, $value, "Process")
    }
  }
}

function Send-JsonResponse {
  param(
    [System.Net.HttpListenerContext]$Context,
    [int]$StatusCode,
    [hashtable]$Payload
  )

  $json = ConvertTo-Json -InputObject $Payload -Compress -Depth 5
  $bytes = $script:Utf8.GetBytes($json)
  $Context.Response.StatusCode = $StatusCode
  $Context.Response.ContentType = "application/json; charset=utf-8"
  $Context.Response.ContentLength64 = $bytes.Length
  $Context.Response.Headers["Cache-Control"] = "no-store"
  $Context.Response.Headers["X-Content-Type-Options"] = "nosniff"
  $Context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
  $Context.Response.Close()
}

function Read-JsonBody {
  param([System.Net.HttpListenerRequest]$Request)

  if ($Request.ContentLength64 -gt 8192) {
    throw [System.ArgumentException]::new("Request body is too large.")
  }

  $reader = [System.IO.StreamReader]::new($Request.InputStream, $Request.ContentEncoding)
  try {
    $raw = $reader.ReadToEnd()
  } finally {
    $reader.Dispose()
  }

  if ([string]::IsNullOrWhiteSpace($raw)) {
    throw [System.ArgumentException]::new("A JSON request body is required.")
  }

  try {
    return ($raw | ConvertFrom-Json)
  } catch {
    throw [System.ArgumentException]::new("The request body must be valid JSON.")
  }
}

function Get-TextHash {
  param([string]$Value)

  $sha256 = [System.Security.Cryptography.SHA256]::Create()
  try {
    $bytes = $script:Utf8.GetBytes($Value)
    return [Convert]::ToBase64String($sha256.ComputeHash($bytes))
  } finally {
    $sha256.Dispose()
  }
}

function Test-FixedTimeString {
  param(
    [string]$Expected,
    [string]$Actual
  )

  $expectedBytes = $script:Utf8.GetBytes($Expected)
  $actualBytes = $script:Utf8.GetBytes($Actual)
  if ($expectedBytes.Length -ne $actualBytes.Length) {
    return $false
  }

  $difference = 0
  for ($index = 0; $index -lt $expectedBytes.Length; $index++) {
    $difference = $difference -bor ($expectedBytes[$index] -bxor $actualBytes[$index])
  }
  return $difference -eq 0
}

function New-SixDigitCode {
  $bytes = New-Object byte[] 4
  $generator = [System.Security.Cryptography.RandomNumberGenerator]::Create()
  try {
    $generator.GetBytes($bytes)
  } finally {
    $generator.Dispose()
  }

  $number = [BitConverter]::ToUInt32($bytes, 0) % 1000000
  return $number.ToString("D6")
}

function Send-ResetEmail {
  param([string]$Code)

  $smtpHost = [Environment]::GetEnvironmentVariable("SMTP_HOST")
  $smtpPort = [Environment]::GetEnvironmentVariable("SMTP_PORT")
  $smtpUser = [Environment]::GetEnvironmentVariable("SMTP_USER")
  $smtpPassword = [Environment]::GetEnvironmentVariable("SMTP_PASSWORD")
  $smtpFrom = [Environment]::GetEnvironmentVariable("SMTP_FROM")
  $adminInbox = [Environment]::GetEnvironmentVariable("ADMIN_RESET_EMAIL")

  if ([string]::IsNullOrWhiteSpace($smtpHost) -or
      [string]::IsNullOrWhiteSpace($smtpPort) -or
      [string]::IsNullOrWhiteSpace($smtpUser) -or
      [string]::IsNullOrWhiteSpace($smtpPassword) -or
      [string]::IsNullOrWhiteSpace($smtpFrom) -or
      [string]::IsNullOrWhiteSpace($adminInbox)) {
    throw [System.InvalidOperationException]::new(
      "SMTP settings are incomplete. Configure SMTP_HOST, SMTP_PORT, SMTP_USER, SMTP_PASSWORD, SMTP_FROM, and ADMIN_RESET_EMAIL in .env."
    )
  }

  $message = New-Object System.Net.Mail.MailMessage
  $client = $null
  try {
    $message.From = [System.Net.Mail.MailAddress]::new($smtpFrom)
    $message.To.Add($adminInbox)
    $message.Subject = "School portal access password reset code"
    $message.Body = "Your school portal reset code is $Code. It expires in 10 minutes. If you did not request this code, you can ignore this email."
    $message.IsBodyHtml = $false

    $client = [System.Net.Mail.SmtpClient]::new($smtpHost, [int]$smtpPort)
    $client.EnableSsl = $true
    $client.UseDefaultCredentials = $false
    $client.Credentials = [System.Net.NetworkCredential]::new($smtpUser, $smtpPassword)
    $client.Timeout = 20000
    $client.Send($message)
  } finally {
    $message.Dispose()
    if ($null -ne $client) {
      $client.Dispose()
    }
  }
}

function Handle-ResetRequest {
  param([System.Net.HttpListenerContext]$Context)

  $clientAddress = $Context.Request.RemoteEndPoint.Address.ToString()
  $now = [DateTime]::UtcNow
  if ($script:LastCodeRequestByClient.ContainsKey($clientAddress)) {
    $elapsed = ($now - $script:LastCodeRequestByClient[$clientAddress]).TotalSeconds
    if ($elapsed -lt 60) {
      Send-JsonResponse $Context 429 @{
        error = "Please wait one minute before requesting another reset code."
      }
      return
    }
  }

  $code = New-SixDigitCode
  try {
    Send-ResetEmail $code
  } catch [System.InvalidOperationException] {
    Send-JsonResponse $Context 503 @{ error = $_.Exception.Message }
    return
  } catch {
    [Console]::Error.WriteLine("SMTP reset email failed: " + $_.Exception.GetType().Name)
    Send-JsonResponse $Context 502 @{
      error = "The reset email could not be sent. Check the SMTP server, sender address, and app password in .env."
    }
    return
  }

  $script:LastCodeRequestByClient[$clientAddress] = $now
  $script:ResetChallenge = @{
    codeHash = Get-TextHash $code
    expiresAt = $now.AddMinutes(10)
    attempts = 0
    clientAddress = $clientAddress
  }

  Send-JsonResponse $Context 200 @{
    ok = $true
    message = "A reset code was sent to the configured admin inbox. It expires in 10 minutes."
  }
}

function Handle-ResetConfirmation {
  param([System.Net.HttpListenerContext]$Context)

  try {
    $body = Read-JsonBody $Context.Request
  } catch [System.ArgumentException] {
    Send-JsonResponse $Context 400 @{ error = $_.Exception.Message }
    return
  }

  $code = [string]$body.code
  if ($code -notmatch '^\d{6}$') {
    Send-JsonResponse $Context 400 @{ error = "Enter the 6-digit reset code." }
    return
  }

  if ($null -eq $script:ResetChallenge) {
    Send-JsonResponse $Context 410 @{ error = "There is no active reset code. Request a new one." }
    return
  }

  $clientAddress = $Context.Request.RemoteEndPoint.Address.ToString()
  if ($clientAddress -ne $script:ResetChallenge.clientAddress) {
    Send-JsonResponse $Context 403 @{ error = "This reset code must be confirmed from the computer that requested it." }
    return
  }

  if ([DateTime]::UtcNow -gt $script:ResetChallenge.expiresAt) {
    $script:ResetChallenge = $null
    Send-JsonResponse $Context 410 @{ error = "The reset code has expired. Request a new one." }
    return
  }

  if ($script:ResetChallenge.attempts -ge 5) {
    $script:ResetChallenge = $null
    Send-JsonResponse $Context 429 @{ error = "Too many incorrect attempts. Request a new reset code." }
    return
  }

  $script:ResetChallenge.attempts++
  $providedHash = Get-TextHash $code
  if (-not (Test-FixedTimeString $script:ResetChallenge.codeHash $providedHash)) {
    $remaining = 5 - $script:ResetChallenge.attempts
    if ($remaining -le 0) {
      $script:ResetChallenge = $null
      Send-JsonResponse $Context 429 @{ error = "Too many incorrect attempts. Request a new reset code." }
      return
    }
    Send-JsonResponse $Context 400 @{
      error = "That reset code is incorrect. $remaining attempts remain."
    }
    return
  }

  $script:ResetChallenge = $null
  Send-JsonResponse $Context 200 @{
    ok = $true
    message = "Reset code verified."
  }
}

function Handle-Request {
  param([System.Net.HttpListenerContext]$Context)

  $path = $Context.Request.Url.AbsolutePath.TrimEnd("/")
  if ([string]::IsNullOrWhiteSpace($path)) {
    $path = "/"
  }

  $isResetRequest = $Context.Request.HttpMethod -eq "POST" -and
    ($path -eq "/api/reset/request" -or $path -eq "/api/reset/confirm")
  if ($isResetRequest -and $Context.Request.Headers["Origin"] -ne $script:ExpectedOrigin) {
    Send-JsonResponse $Context 403 @{ error = "Reset requests must come from the local portal page." }
    return
  }

  if ($Context.Request.HttpMethod -eq "GET" -and $path -eq "/api/health") {
    Send-JsonResponse $Context 200 @{ ok = $true }
    return
  }

  if ($Context.Request.HttpMethod -eq "POST" -and $path -eq "/api/reset/request") {
    Handle-ResetRequest $Context
    return
  }

  if ($Context.Request.HttpMethod -eq "POST" -and $path -eq "/api/reset/confirm") {
    Handle-ResetConfirmation $Context
    return
  }

  if ($Context.Request.HttpMethod -eq "GET" -and ($path -eq "/" -or $path -eq "/index.html")) {
    $filePath = Join-Path $script:RootPath "index.html"
    if (-not (Test-Path $filePath)) {
      Send-JsonResponse $Context 404 @{ error = "Portal page not found." }
      return
    }

    $bytes = [System.IO.File]::ReadAllBytes($filePath)
    $Context.Response.StatusCode = 200
    $Context.Response.ContentType = "text/html; charset=utf-8"
    $Context.Response.ContentLength64 = $bytes.Length
    $Context.Response.Headers["Cache-Control"] = "no-store"
    $Context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $Context.Response.Close()
    return
  }

  Send-JsonResponse $Context 404 @{ error = "Not found." }
}

$port = [Environment]::GetEnvironmentVariable("PORTAL_PORT")
if ([string]::IsNullOrWhiteSpace($port)) {
  $port = "8765"
}
if ($port -notmatch '^\d{1,5}$' -or [int]$port -lt 1024 -or [int]$port -gt 65535) {
  throw "PORTAL_PORT must be a port number between 1024 and 65535."
}
$script:ExpectedOrigin = "http://127.0.0.1:$port"

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://127.0.0.1:$port/")
try {
  $listener.Start()
} catch {
  throw "Could not start the portal server at http://127.0.0.1:$port/. " + $_.Exception.Message
}

Write-Host "School portal server running at http://127.0.0.1:$port/"
Write-Host "Press Ctrl+C to stop the server."

try {
  while ($listener.IsListening) {
    $context = $listener.GetContext()
    try {
      Handle-Request $context
    } catch {
      [Console]::Error.WriteLine("Portal request failed: " + $_.Exception.GetType().Name)
      if ($context.Response.OutputStream.CanWrite) {
        Send-JsonResponse $context 500 @{ error = "The server could not complete the request." }
      }
    }
  }
} finally {
  if ($listener.IsListening) {
    $listener.Stop()
  }
  $listener.Close()
}
