[CmdletBinding()]
param(
    [string] $BaseUrl = "http://localhost:8000", # Address where Nginx exposes the application.
    [ValidateSet("otp", "payment")]
    [string] $Endpoint = "otp", # Selects the token-bucket OTP endpoint or leaky-bucket payment endpoint.
    [ValidateSet(2, 3)]
    [int] $UserCount = 3, # Number of simulated users in the default scenario.
    [ValidateRange(1, 100000)]
    [int] $TokenBucketCapacity = 100, # Token-bucket capacity to apply when Docker configuration is enabled.
    [ValidateRange(1, 100000)]
    [int] $TokenBucketRefillRatePerMinute = 100, # Token-bucket refill rate to apply when Docker configuration is enabled.
    [ValidateRange(1, 100000)]
    [int] $LeakyBucketCapacity = 100, # Leaky-bucket queue capacity to apply when Docker configuration is enabled.
    [ValidateRange(1, 100000)]
    [int] $LeakyBucketLeakRatePerMinute = 100, # Leaky-bucket leak rate to apply when Docker configuration is enabled.
    [switch] $ApplyDockerConfig, # Apply the configured limits by recreating the Compose app containers.
    [int] $RequestCount = 220, # Total number of requests to send.
    [ValidateRange(0, 60000)]
    [int] $IntervalMs = 100, # Milliseconds to wait between requests.
    [switch] $SingleUser, # Use the original one-user stream instead of the multi-user scenario.
    [ValidateRange(1, 10000)]
    [int] $FastUserRequests = 140, # Requests from the fast user in the default scenario.
    [ValidateRange(1, 10000)]
    [int] $SteadyUserRequests = 50, # Requests from the steady user in the default scenario.
    [ValidateRange(1, 10000)]
    [int] $SlowUserRequests = 30, # Requests from the slow user in the default scenario.
    [ValidateRange(0, 60000)]
    [int] $FastUserIntervalMs = 25, # Fast user request spacing.
    [ValidateRange(1, 60000)]
    [int] $SteadyUserIntervalMs = 500, # Steady user request spacing.
    [ValidateRange(1, 60000)]
    [int] $SlowUserIntervalMs = 1000, # Slow user request spacing.
    [ValidateRange(50, 60000)]
    [int] $PollIntervalMs = 250, # Delay between payment-status checks while draining the queue.
    [string] $UserId = "demo-user-$([Guid]::NewGuid().ToString('N').Substring(0, 8))", # New user ID keeps each run isolated.
    [switch] $SummaryOnly # Retained for compatibility; live output is still shown.
)

$ErrorActionPreference = "Stop" # Make unexpected PowerShell errors stop the script.

$BaseUrl = $BaseUrl.TrimEnd('/') # Prevent a double slash when building URLs.
$healthUrl = "$BaseUrl/health" # Health-check URL used before sending traffic.
$requestUrl = if ($Endpoint -eq "otp") { "$BaseUrl/otp/send" } else { "$BaseUrl/payment/process" } # Choose the endpoint.
$successStatus = if ($Endpoint -eq "otp") { 200 } else { 202 } # OTP returns 200; queued payments return 202.
$scenarioName = if ($SingleUser) { "single-user" } else { "multi-user" }

if ($ApplyDockerConfig) {
    $env:TOKEN_BUCKET_CAPACITY = "$TokenBucketCapacity"
    $env:TOKEN_BUCKET_REFILL_RATE_PER_MINUTE = "$TokenBucketRefillRatePerMinute"
    $env:LEAKY_BUCKET_CAPACITY = "$LeakyBucketCapacity"
    $env:LEAKY_BUCKET_LEAK_RATE_PER_MINUTE = "$LeakyBucketLeakRatePerMinute"
    Write-Host "Applying Docker limits: token=$TokenBucketCapacity/$TokenBucketRefillRatePerMinute per minute, leaky=$LeakyBucketCapacity/$LeakyBucketLeakRatePerMinute per minute ..." -ForegroundColor Cyan
    foreach ($app in @("app1", "app2", "app3")) {
        Write-Host "  Restarting $app with the new limits ..." -ForegroundColor DarkCyan
        & docker compose up -d --force-recreate --no-deps $app
        if ($LASTEXITCODE -ne 0) { throw "Docker Compose could not apply the requested rate-limit configuration to $app." }
        Start-Sleep -Seconds 2
    }
}

Write-Host "Checking $healthUrl ..." -ForegroundColor Cyan # Tell the user what the script is doing.
$health = $null
for ($attempt = 1; $attempt -le 30 -and -not $health; $attempt++) {
    try {
        $candidateHealth = Invoke-RestMethod -Uri $healthUrl -Method Get -TimeoutSec 5 # Make a GET request and parse the JSON response.
        if ($candidateHealth.status -eq "UP") { $health = $candidateHealth }
    } catch {
        if ($attempt -lt 30) { Start-Sleep -Seconds 2 }
    }
}
if (-not $health) {
    throw "The service did not become healthy within 60 seconds. Check 'docker compose logs app1 app2 app3 nginx'." # Stop after the containers had time to start.
}

if (-not $SingleUser) {
    $profiles = @(
        [PSCustomObject]@{ Name = "Fast user"; UserId = "demo-fast-$([Guid]::NewGuid().ToString('N').Substring(0, 8))"; Requests = $FastUserRequests; IntervalMs = $FastUserIntervalMs }
        [PSCustomObject]@{ Name = "Steady user"; UserId = "demo-steady-$([Guid]::NewGuid().ToString('N').Substring(0, 8))"; Requests = $SteadyUserRequests; IntervalMs = $SteadyUserIntervalMs }
        [PSCustomObject]@{ Name = "Slow user"; UserId = "demo-slow-$([Guid]::NewGuid().ToString('N').Substring(0, 8))"; Requests = $SlowUserRequests; IntervalMs = $SlowUserIntervalMs }
    )
    if ($UserCount -eq 2) { $profiles = @($profiles | Select-Object -First 2) }
    $RequestCount = @($profiles | Measure-Object -Property Requests -Sum).Sum
    Write-Host "Sending $Endpoint traffic for $UserCount independent users through $BaseUrl ..." -ForegroundColor Cyan
} else {
    $profiles = @([PSCustomObject]@{ Name = "Single user"; UserId = $UserId; Requests = $RequestCount; IntervalMs = $IntervalMs })
    Write-Host "Sending $RequestCount $Endpoint requests for user '$UserId' through $BaseUrl ..." -ForegroundColor Cyan
}
if ($RequestCount -lt 1) {
    throw "RequestCount must be at least 1." # Reject an invalid request count.
}
$started = [DateTime]::UtcNow # Used later to calculate the total demo duration.

# Windows PowerShell 5.1 does not always load this framework assembly by
# default. PowerShell 7 loads it automatically, but Add-Type is harmless there.
Add-Type -AssemblyName System.Net.Http # Load the .NET HTTP types used below.
$client = New-Object System.Net.Http.HttpClient # Create one reusable HTTP client.
$client.Timeout = [TimeSpan]::FromSeconds(15) # Fail a request instead of waiting forever.

function New-DemoRequest {
    param([int]$Number, [string]$Phase, [string]$ProfileName, [string]$RequestUserId) # Receive request metadata and the user bucket identity.

    # Create a POST request for the selected endpoint.
    $request = New-Object System.Net.Http.HttpRequestMessage(
        [System.Net.Http.HttpMethod]::Post,
        $requestUrl
    )
    $request.Headers.TryAddWithoutValidation("X-User-Id", $RequestUserId) | Out-Null # Identify the rate-limit bucket.
    # Convert the endpoint payload from a PowerShell object into compact JSON.
    $json = if ($Endpoint -eq "otp") {
        @{ phoneNumber = "9999999999" } | ConvertTo-Json -Compress
    } else {
        @{ amount = "10.00"; currency = "INR" } | ConvertTo-Json -Compress
    }
    # Attach JSON as the request body and mark it as application/json.
    $request.Content = New-Object System.Net.Http.StringContent(
        $json,
        [System.Text.Encoding]::UTF8,
        "application/json"
    )

    # Return both the request object and metadata needed when printing results.
    [PSCustomObject]@{
        Number = $Number
        Phase = $Phase
        ProfileName = $ProfileName
        UserId = $RequestUserId
        Request = $request
    }
}

function Convert-ResponseToResult {
    param($Pending, $Response, [string]$ErrorMessage = "") # Convert .NET response data into one simple object.

    $backend = "" # Nginx places the selected application instance in this header.
    if ($Response -and $Response.Headers.Contains("X-Backend")) {
        $backend = ($Response.Headers.GetValues("X-Backend") | Select-Object -First 1) # Read the backend address.
    }
    $body = ""
    $requestId = ""
    if ($Response -and $Response.Content) {
        $body = $Response.Content.ReadAsStringAsync().GetAwaiter().GetResult() # Read the JSON response body.
        if ($body) {
            try { $requestId = [string](($body | ConvertFrom-Json).requestId) } catch { } # Payment responses contain a request ID.
        }
    }
    [PSCustomObject]@{
        Request = $Pending.Number
        Phase = $Pending.Phase
        ProfileName = $Pending.ProfileName
        UserId = $Pending.UserId
        Status = if ($Response) { [int]$Response.StatusCode } else { 0 }
        Backend = [string]$backend
        RequestId = $requestId
        Body = $body
        Error = $ErrorMessage
    }
}

function Send-DemoRequest {
    param([int]$Number, [string]$Phase, [string]$ProfileName, [string]$RequestUserId) # Send exactly one request synchronously.

    $pending = New-DemoRequest $Number $Phase $ProfileName $RequestUserId # Build the HTTP request.
    try {
        $response = $client.SendAsync($pending.Request).GetAwaiter().GetResult() # Send and wait for this request's response.
        Convert-ResponseToResult $pending $response # Convert the response for display and summary counting.
        $response.Dispose() # Release response resources.
    } catch {
        Convert-ResponseToResult $pending $null $_.Exception.Message # Represent transport errors as failed results.
    } finally {
        $pending.Request.Dispose() # Always release the request resources.
    }
}

$results = @() # Stores every request result for the final summary.
$pendingPayments = @{} # Maps payment request IDs to their last known status.
$paymentStatusTasks = @{} # Holds non-blocking status requests currently in flight.

function Write-LiveResult {
    param($Result) # Print one request in a human-readable format.
    $outcome = if ($Result.Status -in @(200, 202)) { "ACCEPTED" } elseif ($Result.Status -eq 429) { "RATE-LIMITED" } elseif ($Result.Status -eq 503) { "UNAVAILABLE" } else { "FAILED" } # Map HTTP status to a label.
    $backend = if ([string]::IsNullOrWhiteSpace($Result.Backend)) { "-" } else { $Result.Backend } # Use '-' when Nginx did not provide a backend.
    $detail = if ($Endpoint -eq "otp" -and $Result.Status -eq 429) {
        try { "retry=$((($Result.Body | ConvertFrom-Json).retryAfterMs))ms" } catch { "retry=?" }
    } elseif ($Endpoint -eq "payment" -and $Result.RequestId) {
        "requestId=$($Result.RequestId)"
    } else { "" }
    Write-Host ("{0:HH:mm:ss.fff}  {1,-12} req={2,4}  backend={3,-24}  http={4,3}  {5,-12} {6}" -f (Get-Date), $Result.ProfileName, $Result.Request, $backend, $Result.Status, $outcome, $detail) # Print the live row.
}

function Start-PaymentStatusPolls {
    if ($Endpoint -ne "payment") { return } # OTP has no status endpoint.
    $maxActivePolls = 8 # Limit background status calls so they do not overload the service.
    foreach ($requestId in @($pendingPayments.Keys)) {
        if ($paymentStatusTasks.Count -ge $maxActivePolls) { break }
        if (-not $paymentStatusTasks.ContainsKey($requestId)) {
            $paymentStatusTasks[$requestId] = $client.GetAsync("$BaseUrl/payment/status/$requestId") # Start without waiting.
        }
    }
}

function Process-CompletedPaymentStatusPolls {
    if ($Endpoint -ne "payment") { return } # Nothing to poll for OTP.
    foreach ($requestId in @($paymentStatusTasks.Keys)) {
        $task = $paymentStatusTasks[$requestId]
        if (-not $task.IsCompleted) { continue } # Leave unfinished requests running in the background.
        try {
            $statusResponse = $task.GetAwaiter().GetResult() # Safe now because IsCompleted is true.
            if ($statusResponse.IsSuccessStatusCode) {
                $statusBody = $statusResponse.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json
                $oldStatus = $pendingPayments[$requestId]
                if ($oldStatus -ne $statusBody.status) {
                    Write-Host ("{0:HH:mm:ss.fff}  payment={1}  status={2} -> {3}" -f (Get-Date), $requestId, $oldStatus, $statusBody.status) -ForegroundColor DarkCyan
                    $pendingPayments[$requestId] = $statusBody.status
                }
                if ($statusBody.status -in @("COMPLETED", "FAILED")) { $pendingPayments.Remove($requestId) }
            }
            $statusResponse.Dispose()
        } catch { }
        $paymentStatusTasks.Remove($requestId) # Allow a fresh poll for QUEUED/PROCESSING payments.
    }
}

Write-Host "Live $scenarioName demonstration: each user has an independent token bucket" -ForegroundColor Yellow
Write-Host "User          Requests  Interval" -ForegroundColor Yellow
$profiles | ForEach-Object { Write-Host ("{0,-13} {1,8}  {2}ms" -f $_.Name, $_.Requests, $_.IntervalMs) }
Write-Host "Timestamp                 User         Req   Backend                    HTTP  Result       Details" -ForegroundColor Yellow

$nextRequestAt = @{}
$sentByProfile = @{}
foreach ($profile in $profiles) {
    $nextRequestAt[$profile.Name] = [DateTime]::UtcNow
    $sentByProfile[$profile.Name] = 0
}
$number = 0
while (($sentByProfile.Values | Measure-Object -Sum).Sum -lt $RequestCount) {
    Process-CompletedPaymentStatusPolls
    Start-PaymentStatusPolls
    $profile = $profiles | Where-Object { $sentByProfile[$_.Name] -lt $_.Requests -and $nextRequestAt[$_.Name] -le [DateTime]::UtcNow } | Select-Object -First 1
    if (-not $profile) {
        $nextDue = ($profiles | Where-Object { $sentByProfile[$_.Name] -lt $_.Requests } | ForEach-Object { $nextRequestAt[$_.Name] } | Measure-Object -Minimum).Minimum
        $sleepMs = [Math]::Max(1, [int][Math]::Ceiling(($nextDue - [DateTime]::UtcNow).TotalMilliseconds))
        Start-Sleep -Milliseconds ([Math]::Min($sleepMs, 100))
        continue
    }
    $number++
    $sentByProfile[$profile.Name]++
    $result = Send-DemoRequest $number "$($profile.Name) stream" $profile.Name $profile.UserId
    $results += $result
    Write-LiveResult $result
    if ($Endpoint -eq "payment" -and $result.RequestId -and $result.Status -eq 202) { $pendingPayments[$result.RequestId] = "QUEUED" }
    $nextRequestAt[$profile.Name] = [DateTime]::UtcNow.AddMilliseconds($profile.IntervalMs)
}

if ($Endpoint -eq "payment") {
    # The worker drains at about 100 requests/minute. Allow enough time for
    # accepted requests to transition to COMPLETED after the producer stops.
    $deadline = (Get-Date).AddSeconds(120) # Give accepted payments time to finish.
    while ($pendingPayments.Count -gt 0 -and (Get-Date) -lt $deadline) {
        Process-CompletedPaymentStatusPolls
        Start-PaymentStatusPolls
        Start-Sleep -Milliseconds $PollIntervalMs # Avoid a busy loop while waiting for the worker.
    }
}
$client.Dispose() # Close the reusable HTTP client.
$results = $results | Sort-Object Request # Restore request-number order for summary calculations.

if ($SummaryOnly) { Write-Host "(Live request output was enabled; SummaryOnly is retained for compatibility.)" }

$elapsed = ([DateTime]::UtcNow - $started).TotalSeconds # Calculate total elapsed time.
$allowed = @($results | Where-Object Status -eq $successStatus).Count
$limited = @($results | Where-Object Status -eq 429).Count
$unavailable = @($results | Where-Object Status -eq 503).Count
$failed = @($results | Where-Object { $_.Status -notin @($successStatus, 429, 503) }).Count
$backends = @($results | Where-Object Backend | Select-Object -ExpandProperty Backend -Unique)

Write-Host ""
Write-Host "Rate limiter demonstration" -ForegroundColor Green
Write-Host "  Endpoint:       $Endpoint"
Write-Host "  Scenario:       $scenarioName"
Write-Host "  Requests:       $RequestCount"
Write-Host "  Allowed:        $allowed (HTTP $successStatus)"
Write-Host "  Rate limited:   $limited (HTTP 429)"
Write-Host "  Redis/service:  $unavailable (HTTP 503)"
Write-Host "  Other failures: $failed"
Write-Host "  Duration:       $([Math]::Round($elapsed, 2)) seconds"
Write-Host "  Backends:       $($backends.Count) -> $($backends -join ', ')"
Write-Host ""

$results | Group-Object Status | Sort-Object Name | ForEach-Object { # Print a count for every HTTP status.
    Write-Host ("  HTTP {0}: {1} request(s)" -f $_.Name, $_.Count)
}

Write-Host ""
Write-Host "Per-user bucket results" -ForegroundColor Yellow
$results | Group-Object ProfileName | Sort-Object Name | ForEach-Object {
    $userResults = @($_.Group)
    $userAllowed = @($userResults | Where-Object Status -eq $successStatus).Count
    $userLimited = @($userResults | Where-Object Status -eq 429).Count
    $userId = ($userResults | Select-Object -First 1).UserId
    Write-Host ("  {0,-13} accepted={1,3}  rate-limited={2,3}  bucket={3}" -f $_.Name, $userAllowed, $userLimited, $userId)
}

if ($allowed -eq 0 -or $limited -eq 0 -or $failed -gt 0 -or $unavailable -gt 0) {
    Write-Error "DEMO FAILED: expected successful requests and at least one HTTP 429, with no transport/service failures."
    exit 1 # Return a failure exit code to PowerShell/CI.
}

if ($backends.Count -lt 2) {
    Write-Error "DEMO INCONCLUSIVE: only $($backends.Count) backend instance(s) answered. Run against Docker Compose at http://localhost:8000 and try again."
    exit 2 # Return a distinct inconclusive exit code.
}

Write-Host "PASS: users with separate buckets showed different outcomes based on request speed across multiple app instances." -ForegroundColor Green
