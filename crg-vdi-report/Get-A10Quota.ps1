<#
.SYNOPSIS
    Read-only: vCPU quota for the NVadsA10_v5 family per subscription and region.

.DESCRIPTION
    Finds subscriptions whose name matches any of -SubscriptionNameMatch (or uses -SubscriptionIds),
    reads Get-AzVMUsage for each region, and shows used / limit / free vCPUs plus how many more
    12-vCPU NV12ads_A10_v5 VMs fit. Writes a CSV. Works in Windows PowerShell 5.1 and PowerShell 7.

.EXAMPLE
    .\Get-A10Quota.ps1
    .\Get-A10Quota.ps1 -Regions all -HideZeroLimit $true
    .\Get-A10Quota.ps1 -SubscriptionIds '6a4c34f9-7cc1-4a6a-94d0-28419a19ef22'
#>
param(
    # Subscriptions whose name contains ANY of these texts (case-insensitive)
   # [string[]] $SubscriptionNameMatch = @('PLM', 'EA EMEA Dublin'),
    # Or give subscription IDs directly (overrides the name match)
    [string[]] $SubscriptionIds       = @('09168531-83ff-41b9-b864-3ceccb34f76d','6a4c34f9-7cc1-4a6a-94d0-28419a19ef22'),
    # Regions to check. 'all' = every region the subscription can deploy VMs to,
    # or list specific ones, e.g. @('northeurope','brazilsouth','eastus')
    [string[]] $Regions               = @('all'),
    # Hide regions where the A10 quota limit is 0 (no A10 quota there at all)
    [bool]     $HideZeroLimit         = $true,
    [string]   $QuotaPattern          = 'NVADSA10v5',   # quota family name contains this
    [int]      $VcpuPerVm             = 12,             # Standard_NV12ads_A10_v5
    [string]   $OutputFolder          = (Join-Path (Get-Location) 'crg-report')
)

$ErrorActionPreference = 'Stop'
if (-not (Get-AzContext)) { Connect-AzAccount | Out-Null }

# ---- subscriptions
$allSubs = @(Get-AzSubscription -WarningAction SilentlyContinue | Where-Object { $_.State -eq 'Enabled' })
if ($SubscriptionIds.Count -gt 0) {
    $subs = @($allSubs | Where-Object { $SubscriptionIds -contains $_.Id })
} else {
    $subs = @($allSubs | Where-Object {
        $n = $_.Name
        @($SubscriptionNameMatch | Where-Object { $n -like "*$_*" }).Count -gt 0
    })
}
if ($subs.Count -eq 0) { throw 'No matching subscriptions found. Check the names/IDs and your access.' }
Write-Output "Subscriptions: $(($subs | ForEach-Object { $_.Name }) -join ' | ')"

# ---- quota per subscription and region
$rows = foreach ($s in $subs) {
    Set-AzContext -SubscriptionId $s.Id -WarningAction SilentlyContinue | Out-Null
    $regionList = $Regions
    if ($Regions -contains 'all') {
        $regionList = @(Get-AzLocation | Where-Object { $_.Providers -contains 'Microsoft.Compute' } |
                        ForEach-Object { $_.Location } | Sort-Object -Unique)
        Write-Output "$($s.Name): checking $($regionList.Count) regions..."
    }
    foreach ($r in $regionList) {
        try {
            $usage = @(Get-AzVMUsage -Location $r)
        } catch {
            Write-Warning "$($s.Name) / $r : $($_.Exception.Message)"
            continue
        }
        foreach ($u in $usage) {
            if (-not $u.Name) { continue }
            $name = [string]$u.Name.Value
            if ($name -notmatch $QuotaPattern) { continue }
            $limit = [int]$u.Limit
            $used  = [int]$u.CurrentValue
            if ($HideZeroLimit -and $limit -eq 0) { continue }
            [pscustomobject]@{
                Subscription   = $s.Name
                SubscriptionId = $s.Id
                Region         = $r
                Quota          = [string]$u.Name.LocalizedValue
                UsedVcpu       = $used
                LimitVcpu      = $limit
                FreeVcpu       = $limit - $used
                PctUsed        = if ($limit -gt 0) { [math]::Round(100 * $used / $limit, 1) } else { $null }
                MoreNV12Vms    = if ($limit -gt 0) { [math]::Floor(($limit - $used) / $VcpuPerVm) } else { 0 }
            }
        }
    }
}
$rows = @($rows)

$rows | Sort-Object Subscription, Region, Quota | Format-Table -AutoSize | Out-String -Width 220 | Write-Output

New-Item -ItemType Directory -Path $OutputFolder -Force | Out-Null
$csv = Join-Path $OutputFolder ("a10-quota_{0}.csv" -f (Get-Date -Format 'yyyy-MM-dd_HHmm'))
$rows | Export-Csv -Path $csv -NoTypeInformation -Encoding UTF8
Write-Output "Wrote $csv"
