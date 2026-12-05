#Requires -Version 7.0
<#
.SYNOPSIS
    Tests how Copy-FoundryBilledUsage.ps1 sends rows when the network fails: a broken batch is never sent twice under
    the same run, and HTTP errors still stop the copy.

.DESCRIPTION
    Loads Send-Rows, Send-RowBatches and Test-TransientError from the copy script without running the script, and
    replaces Invoke-WebRequest, Get-AccessToken and Start-Sleep, so it needs no Azure access.
    Run it from anywhere: ./billing-audit/tests/Test-SendRows.ps1
#>
$ErrorActionPreference = 'Stop'
$script = Join-Path $PSScriptRoot '..' 'Copy-FoundryBilledUsage.ps1'
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $script), [ref]$null, [ref]$null)
foreach ($name in 'Send-Rows', 'Send-RowBatches', 'Test-TransientError', 'Get-RetryDelaySeconds') {
    $def = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $false) | Select-Object -First 1
    if (-not $def) { throw "$name not found in $script." }
    . ([scriptblock]::Create($def.Extent.Text))
}

$LogsIngestionEndpoint = 'https://dcr-foundry-billing-audit-abcd.eastus2-1.ingest.monitor.azure.com'
$DataCollectionRuleImmutableId = 'dcr-00000000000000000000000000000000'
$StreamName = 'Custom-FoundryBilledUsage'
$SubscriptionList = @('00000000-0000-0000-0000-000000000000')
$BatchSize = 2
$MaxRetries = 8
function Get-AccessToken { 'token' }
function Start-Sleep { }
function Write-Warning([string] $Message) { $script:warnings.Add($Message) }

# Each call takes the next planned result: 'reset' throws the error a broken connection gives, a number is a status code.
function Invoke-WebRequest {
    param($Method, $Uri, $Headers, $ContentType, $Body, [switch] $SkipHttpErrorCheck)
    $script:sent.Add(([Text.Encoding]::UTF8.GetString($Body) | ConvertFrom-Json))
    $next = if ($script:plan.Count) { $script:plan.Dequeue() } else { 204 }
    if ($next -eq 'reset') {
        $io = [System.IO.IOException]::new('Unable to read data from the transport connection: An existing connection was forcibly closed by the remote host.')
        throw [System.Net.Http.HttpRequestException]::new('An error occurred while sending the request.', $io)
    }
    [pscustomobject]@{ StatusCode = [int]$next; Content = '{"error":"test"}'; Headers = @{} }
}

function New-Rows {
    # Two runs, each with its data before its coverage row, as the copy builds them.
    foreach ($run in 'run-a', 'run-b') {
        foreach ($meter in 'Input', '(copy coverage)') {
            [pscustomobject][ordered]@{ TimeGenerated = '2026-01-01T06:00:00.0000000Z'; RunId = $run; Meter = $meter; Quantity = 1.0 }
        }
    }
}
function Reset-Test([object[]] $Plan) {
    $script:sent = [System.Collections.Generic.List[object]]::new()
    $script:warnings = [System.Collections.Generic.List[string]]::new()
    $script:plan = [System.Collections.Generic.Queue[object]]::new()
    foreach ($p in $Plan) { $script:plan.Enqueue($p) }
}

$failed = 0
function Test-Case([string] $Name, [scriptblock] $Check) {
    try { & $Check; Write-Host "PASS  $Name" }
    catch { $script:failed++; Write-Host "FAIL  $Name : $($_.Exception.Message)" }
}
function Assert([bool] $Condition, [string] $Message) { if (-not $Condition) { throw $Message } }

Test-Case 'A network error sends every row again under new run IDs and a later time' {
    Reset-Test @(204, 'reset')
    $rows = @(New-Rows)
    Send-Rows -Rows $rows
    # Calls: batch 1 of pass 1, batch 2 of pass 1 (broken), then both batches of pass 2.
    Assert ($sent.Count -eq 4) "Expected 4 calls, got $($sent.Count)."
    $first = @($sent[0]) + @($sent[1]); $second = @($sent[2]) + @($sent[3])
    Assert ($second.Count -eq 4) "Pass 2 sent $($second.Count) rows, expected all 4."
    $newIds = @($second.RunId | Sort-Object -Unique)
    Assert ($newIds.Count -eq 2) "Pass 2 used $($newIds.Count) run IDs, expected one per original run."
    Assert (-not ($newIds | Where-Object { $_ -in 'run-a', 'run-b' })) 'Pass 2 reused an original run ID.'
    Assert (($second | Where-Object { $_.RunId -eq $second[0].RunId }).Meter -join ',' -eq 'Input,(copy coverage)') 'Pass 2 split or reordered a run.'
    Assert (@($second | Where-Object { [datetime]$_.TimeGenerated -le [datetime]'2026-01-01T06:00:00Z' }).Count -eq 0) 'Pass 2 kept the old TimeGenerated.'
    Assert ($rows[0].RunId -eq 'run-a' -and $rows[0].TimeGenerated -eq '2026-01-01T06:00:00.0000000Z') "The caller's rows were changed."
    Assert ($warnings.Count -eq 1 -and $warnings[0] -match 'again under new run IDs') "Expected one warning, got: $($warnings -join ' | ')"
}

Test-Case 'Three broken passes stop the copy' {
    Reset-Test @('reset', 'reset', 'reset')
    $threw = $false
    try { Send-Rows -Rows @(New-Rows) } catch { $threw = $_.Exception.InnerException -is [System.IO.IOException] }
    Assert $threw 'Expected the network error after three passes.'
    Assert ($sent.Count -eq 3) "Expected 3 calls, got $($sent.Count)."
}

Test-Case 'HTTP 403 stops at once, with no resend' {
    Reset-Test @(403)
    $message = ''
    try { Send-Rows -Rows @(New-Rows) } catch { $message = $_.Exception.Message }
    Assert ($message -match 'Monitoring Metrics Publisher') "Unexpected error: $message"
    Assert ($sent.Count -eq 1) "Expected 1 call, got $($sent.Count)."
}

Test-Case 'HTTP 429 retries the same batch under the same run' {
    Reset-Test @(429, 204, 204)
    Send-Rows -Rows @(New-Rows)
    Assert ($sent.Count -eq 3) "Expected 3 calls, got $($sent.Count)."
    Assert (@($sent[0]).RunId -join ',' -eq 'run-a,run-a' -and @($sent[1]).RunId -join ',' -eq 'run-a,run-a') 'The throttled batch was not sent again as it was.'
}

Test-Case 'An HTTP error status is not a network error' {
    $e = [System.Management.Automation.ErrorRecord]::new([Microsoft.PowerShell.Commands.HttpResponseException]::new('Response status code does not indicate success: 400.', [System.Net.Http.HttpResponseMessage]::new(400)), 'x', 'InvalidOperation', $null)
    Assert (-not (Test-TransientError $e)) 'HttpResponseException was treated as a network error.'
}

if ($failed) { Write-Host "$failed test(s) failed."; exit 1 }
Write-Host 'All send tests passed.'
