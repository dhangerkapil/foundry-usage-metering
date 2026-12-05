#Requires -Version 7.0
<#
.SYNOPSIS
    Tests how Copy-FoundryBilledUsage.ps1 reads Anthropic's pricing page: the rates it returns from a made-up sample
    page, and that every structural change it doesn't know makes it fail rather than return wrong rates.

.DESCRIPTION
    Loads ConvertFrom-ClaudePricingPage from the copy script without running the script, so it needs no Azure access.
    Run it from anywhere: ./billing-audit/tests/Test-ClaudePricingPage.ps1
#>
$ErrorActionPreference = 'Stop'
$script = Join-Path $PSScriptRoot '..' 'Copy-FoundryBilledUsage.ps1'
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $script), [ref]$null, [ref]$null)
$def = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'ConvertFrom-ClaudePricingPage' }, $false) | Select-Object -First 1
if (-not $def) { throw "ConvertFrom-ClaudePricingPage not found in $script." }
. ([scriptblock]::Create($def.Extent.Text))

$sample = (Get-Content -Raw (Join-Path $PSScriptRoot 'claude-pricing-sample.md')) -replace "`r`n", "`n"
$failed = 0
function Test-Case([string] $Name, [scriptblock] $Check) {
    try { & $Check; Write-Host "PASS  $Name" }
    catch { $script:failed++; Write-Host "FAIL  $Name : $($_.Exception.Message)" }
}
function Assert([bool] $Condition, [string] $Message) { if (-not $Condition) { throw $Message } }
function Assert-Throws([string] $Markdown, [string] $Pattern) {
    try { $null = ConvertFrom-ClaudePricingPage $Markdown } catch { if ($_.Exception.Message -notmatch $Pattern) { throw "Threw '$($_.Exception.Message)', expected /$Pattern/." }; return }
    throw "Didn't throw; expected /$Pattern/."
}
function Get-Key($Rows) { ($Rows | Sort-Object Model, Tier | ForEach-Object { '{0}|{1}|{2}|{3}|{4}|{5}|{6}|{7}' -f $_.Model, $_.Tier, $_.InputPerM, $_.CacheWrite5mPerM, $_.CacheWrite1hPerM, $_.CacheReadPerM, $_.OutputPerM, $_.DataZoneMultiplier }) -join "`n" }
function Swap-Columns([string] $Markdown, [int] $A, [int] $B) {
    # Swaps two columns of the model pricing table only: the header, the separator and every row.
    $inTable = $false
    (($Markdown -split "`r?`n") | ForEach-Object {
        if ($_ -match '^\|\s*Model\s*\|\s*Base input') { $inTable = $true }
        elseif ($inTable -and -not $_.StartsWith('|')) { $inTable = $false }
        if ($inTable) { $c = @($_.Trim().Trim('|') -split '\|'); $x = $c[$A]; $c[$A] = $c[$B]; $c[$B] = $x; '|' + ($c -join '|') + '|' } else { $_ }
    }) -join "`n"
}

$base = ConvertFrom-ClaudePricingPage $sample

Test-Case 'Sample: 7 rows, 6 priced, the Haiku tier kept apart' {
    Assert ($base.Rows.Count -eq 7) "Rows: $($base.Rows.Count)"
    Assert (@($base.Rows | Where-Object { -not $_.Tier }).Count -eq 6) 'Priced rows'
    Assert (@($base.Rows | Where-Object Tier).Tier -eq 'prompts over 100,000 tokens') 'Tier'
    Assert ($base.Warnings.Count -eq 0) "Warnings: $($base.Warnings -join ' / ')"
    Assert ($base.DataZone -eq 'Claude 4.6 and later x1.1') "Data Zone: $($base.DataZone)"
}
Test-Case 'Sample: names, rates, footnotes and notes in brackets' {
    $o = $base.Rows | Where-Object Model -eq 'claude-opus-9-5'
    Assert ($o.InputPerM -eq 5 -and $o.CacheWrite5mPerM -eq 6.25 -and $o.CacheWrite1hPerM -eq 10 -and $o.CacheReadPerM -eq 0.5 -and $o.OutputPerM -eq 25) 'claude-opus-9-5 rates'
    Assert ($o.DisplayName -eq 'Claude Opus 9.5') "DisplayName: $($o.DisplayName)"
    Assert (@($base.Rows | Where-Object Model -eq 'claude-opus-9').Count -eq 1) 'claude-opus-9, with its note dropped'
    $h = $base.Rows | Where-Object { $_.Model -eq 'claude-haiku-9-5' -and -not $_.Tier }
    Assert ($h.InputPerM -eq 0.1 -and $h.CacheReadPerM -eq 0.01) 'claude-haiku-9-5 up to 100,000 tokens'
}
Test-Case 'Sample: Data Zone multiplier by model version' {
    $dz = @{}; foreach ($r in $base.Rows | Where-Object { -not $_.Tier }) { $dz[$r.Model] = $r.DataZoneMultiplier }
    Assert ($dz['claude-opus-9-5'] -eq 1.1 -and $dz['claude-opus-9'] -eq 1.1 -and $dz['claude-haiku-9-5'] -eq 1.1) '4.6 and later: 1.1'
    Assert ($dz['claude-sonnet-4-5'] -eq 1.0 -and $dz['claude-haiku-4-5'] -eq 1.0) 'Earlier: 1.0'
}
Test-Case 'Sample: fast mode keeps the base model cache ratios' {
    $f = $base.Rows | Where-Object Model -eq 'claude-opus-9-5-fast'
    Assert ($f.InputPerM -eq 10 -and $f.OutputPerM -eq 50 -and $f.CacheReadPerM -eq 1 -and $f.CacheWrite5mPerM -eq 12.5 -and $f.CacheWrite1hPerM -eq 20 -and $f.DataZoneMultiplier -eq 1.1) 'claude-opus-9-5-fast'
}
Test-Case 'Columns in another order give the same rates' {
    $swapped = ConvertFrom-ClaudePricingPage (Swap-Columns $sample 1 5)
    Assert ((Get-Key $swapped.Rows) -ceq (Get-Key $base.Rows)) 'Rates differ after swapping Base input and Output'
}
Test-Case 'A new column is reported, and the rates stay the same' {
    # A seventh column in the model pricing table only: its header, its separator and a cell on each row.
    $md = $sample -replace '\| Output tokens \|', '| Output tokens | Batch input |' -replace '(?m)^(\| :---- (?:\| :---- ){5}\|)$', '$1 :---- |' -replace '(?m)^(\| Claude (?:[^|\n]*\|){6})$', '$1 $$9 / MTok |'
    $r = ConvertFrom-ClaudePricingPage $md
    Assert ((Get-Key $r.Rows) -ceq (Get-Key $base.Rows)) 'Rates differ'
    Assert (@($r.Warnings -match 'Batch input').Count -eq 1) "Warnings: $($r.Warnings -join ' / ')"
}
Test-Case 'A model the script can''t name is skipped and reported' {
    $md = $sample -replace '\| Claude Sonnet 4\.5 \|', '| Claude 3.7 Sonnet |'
    $r = ConvertFrom-ClaudePricingPage $md
    Assert ($r.Rows.Count -eq 6) "Rows: $($r.Rows.Count)"
    Assert (@($r.Warnings -match 'Claude 3\.7 Sonnet').Count -eq 1) "Warnings: $($r.Warnings -join ' / ')"
}
Test-Case 'A CCU price other than $0.01 is reported' {
    $r = ConvertFrom-ClaudePricingPage ($sample -replace '\$0\.01 USD per CCU', '$$0.02 USD per CCU')
    Assert (@($r.Warnings -match '0\.02 per CCU').Count -eq 1) "Warnings: $($r.Warnings -join ' / ')"
}
Test-Case 'Fails: the model pricing section is missing' { Assert-Throws ($sample -replace '## Model pricing', '## Model prices') "section '## Model pricing' wasn't found" }
Test-Case 'Fails: a price per thousand tokens' { Assert-Throws ($sample -replace '\| \$3 / MTok \|', '| $$3 / KTok |') 'per million tokens' }
Test-Case 'Fails: a price that is out of range' { Assert-Throws ($sample -replace '\| \$25 / MTok \|', '| $$25000 / MTok |') 'out of range' }
Test-Case 'Fails: a cell missing from a row' { Assert-Throws ($sample -replace '\| \$15 / MTok \|', '|') 'cells, not' }
Test-Case 'Fails: a needed column is missing' { Assert-Throws ($sample -replace '\| Cache hits and refreshes \|', '| Cache reads |') 'no column for Read' }
Test-Case 'Fails: a model listed twice' { Assert-Throws ($sample -replace '\| Claude Haiku 4\.5 \|', '| Claude Sonnet 4.5 |') 'listed twice' }
Test-Case 'Fails: the data residency rule is missing' { Assert-Throws ($sample -replace 'incurs a 1\.1x multiplier', 'costs more') 'data residency rule was found 0 times' }
Test-Case 'Fails: fast mode for a model without a base row' { Assert-Throws ($sample -replace '\| Claude Opus 9\.5 \| \$10 USD', '| Claude Opus 8.5 | $$10 USD') 'no row in the model pricing table' }
Test-Case 'Fast mode: more columns are reported, and the input and output rates stay the same' {
    $md = $sample -replace '\| Model \| Input \| Output \|', '| Model | Input | Output | Batch input | Batch output |' -replace '(?m)^(\| ----- \| ----- \| ----- \|)$', '$1 ----- | ----- |' -replace '(\| Claude Opus 9\.5 \| \$10 USD / MTok \| \$50 USD / MTok \|)', '$1 $$5 USD / MTok | $$25 USD / MTok |'
    $r = ConvertFrom-ClaudePricingPage $md
    Assert ((Get-Key $r.Rows) -ceq (Get-Key $base.Rows)) 'Rates differ'
    Assert (@($r.Warnings -match 'fast mode table has a column').Count -eq 2) "Warnings: $($r.Warnings -join ' / ')"
}
Test-Case 'Fails: fast mode has two input columns' {
    $md = $sample -replace '\| Model \| Input \| Output \|', '| Model | Input (up to 200K tokens) | Input (over 200K tokens) | Output |' -replace '(?m)^(\| ----- \| ----- \| ----- \|)$', '$1 ----- |' -replace '(\| Claude Opus 9\.5 \| \$10 USD / MTok \|)', '$1 $$20 USD / MTok |'
    Assert-Throws $md 'several columns for Input'
}
Test-Case 'Fast mode: a prompt-length tier is read as a tier' {
    $md = $sample -replace '(\| Claude Opus 9\.5 \| \$10 USD / MTok \| \$50 USD / MTok \|)', "`$1`n| Claude Opus 9.5 (for prompts over 200,000 tokens) | `$`$20 USD / MTok | `$`$75 USD / MTok |"
    $r = ConvertFrom-ClaudePricingPage $md
    $fast = @($r.Rows | Where-Object Model -eq 'claude-opus-9-5-fast')
    Assert ($fast.Count -eq 2) "Fast rows: $($fast.Count)"
    Assert (($fast | Where-Object { -not $_.Tier }).InputPerM -eq 10 -and ($fast | Where-Object Tier -eq 'prompts over 200,000 tokens').InputPerM -eq 20) 'Tier rates'
}
Test-Case 'Fails: too few models to be the pricing page' {
    $few = ($sample -split "`r?`n" | Where-Object { $_ -notmatch '^\| Claude (Sonnet|Haiku)' }) -join "`n"
    Assert-Throws $few 'models were read'
}

if ($failed) { Write-Host "$failed test(s) failed."; exit 1 }
Write-Host 'All Claude pricing page tests passed.'
