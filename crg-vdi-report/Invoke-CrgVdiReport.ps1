<#
.SYNOPSIS
    Daily CRG / ODCR report for VDI (AVD) session hosts.

.DESCRIPTION
    For every Capacity Reservation Group (CRG) in the target regions this runbook:
      1. Reads each capacity reservation (SKU, zone, reserved quantity, VMs associated / allocated).
      2. Finds every VDI VM in the same regions and checks whether it is associated with a CRG.
      3. Flags "double pay": reserved slots sitting idle while matching VDIs run OUTSIDE the CRG.
      4. Estimates the monthly cost of idle reserved slots (Azure retail price, optional discount).
      5. Checks the North Europe cap agreed with Microsoft (default 1005).
      6. Writes the results as CSV files to OutputFolder.

    Read-only: it only pulls data. It never changes a VM, CRG or reservation.

.NOTES
    Works in Windows PowerShell 5.1 and PowerShell 7+, with Az.Accounts, Az.Compute and Az.ResourceGraph
    (Azure Cloud Shell already has them). Reader role on the CRG and VDI subscriptions is enough.

.EXAMPLE
    ./Invoke-CrgVdiReport.ps1 -OutputFolder ./crg-report -DiscountPercent 0
#>
param(
    # Azure region names (lowercase, no spaces). Brazil South = brazilsouth.
    [string[]] $Regions            = @('northeurope', 'brazilsouth', 'eastus'),

    # Searches the whole tenant. Only CRGs and VDIs whose resource group or name contains this text are used.
    [string]   $ResourceGroupNameContains = '07839',

    # Optional: limit to subscriptions whose name contains this text. Empty = every subscription in the tenant.
    [string]   $SubscriptionNameContains = '',

    # Leave empty to auto-discover every CRG in the regions above via Resource Graph.
    [string[]] $CrgResourceIds     = @(),

    # VDI = this VM size (NVadsA10_v5, 12 vCPU). Add more sizes here if that ever changes.
    [string[]] $VdiSkus            = @('Standard_NV12ads_A10_v5'),

    # Optional extra filters on top of the size (tag and/or name regex). Leave empty to use size only.
    [string]   $VdiTagName         = '',
    [string]   $VdiTagValue        = '',
    [string]   $VdiNameRegex       = '',

    # Microsoft capacity cap
    [string]   $CapRegion          = 'northeurope',
    [int]      $CapLimit           = 1005,
    [int]      $CapWarnPercent     = 95,
    # 'Total' = every VDI VM that exists (running or stopped); 'Running' = only running VMs
    [ValidateSet('Total', 'Running')]
    [string]   $CapMetric          = 'Running',

    # Pricing (Azure retail list price; set your EA/MCA discount to get closer to the real bill)
    [string]   $Currency           = 'EUR',
    [double]   $DiscountPercent    = 0,
    [bool]     $IncludeWindowsLicence = $false,   # AVD normally uses licence rights -> base (Linux) compute rate

    # Where the CSV files are written
    [string]   $OutputFolder       = (Join-Path (Get-Location) 'crg-report'),

    # $true when running as an Azure Automation runbook; $false uses your own sign-in (Cloud Shell / laptop)
    [bool]     $UseManagedIdentity = $false
)

$ErrorActionPreference = 'Stop'
$ApiVersion  = '2024-03-01'
$HoursPerMonth = 730
$Regions = $Regions | ForEach-Object { $_.ToLower().Replace(' ', '') }
$RunTime = Get-Date

# ---------------------------------------------------------------- connect
if ($UseManagedIdentity) {
    Disable-AzContextAutosave -Scope Process | Out-Null
    Connect-AzAccount -Identity | Out-Null
} elseif (-not (Get-AzContext)) {
    Connect-AzAccount | Out-Null
}
Write-Output "Connected as $((Get-AzContext).Account.Id)"

# ---------------------------------------------------------------- helpers
function Invoke-Arg {
    param([string] $Query)
    $rows = [System.Collections.Generic.List[object]]::new()
    $skip = $null
    do {
        $p = @{ Query = $Query; First = 1000 }
        if ($script:SubIds) { $p.Subscription = $script:SubIds } else { $p.UseTenantScope = $true }
        if ($skip) { $p.SkipToken = $skip }
        $resp = Search-AzGraph @p
        foreach ($r in $resp.Data) { $rows.Add($r) }
        $skip = $resp.SkipToken
    } while ($skip)
    return $rows
}

function Invoke-ArmGet {
    param([string] $Path)
    $resp = Invoke-AzRestMethod -Path $Path -Method GET
    if ($resp.StatusCode -ge 300) { throw "GET $Path failed ($($resp.StatusCode)): $($resp.Content)" }
    return ($resp.Content | ConvertFrom-Json)
}

$script:PriceCache = @{}
function Get-HourlyPrice {
    param([string] $Region, [string] $Sku)
    $key = "$Region|$Sku"
    if ($script:PriceCache.ContainsKey($key)) { return $script:PriceCache[$key] }

    $filter = "serviceName eq 'Virtual Machines' and armRegionName eq '$Region' and armSkuName eq '$Sku' and priceType eq 'Consumption'"
    $uri = "https://prices.azure.com/api/retail/prices?currencyCode='$Currency'&`$filter=$([uri]::EscapeDataString($filter))"
    $price = $null
    try {
        $items = (Invoke-RestMethod -Uri $uri -Method Get).Items |
            Where-Object { $_.skuName -notmatch 'Spot|Low Priority' -and $_.unitOfMeasure -eq '1 Hour' }
        if ($IncludeWindowsLicence) { $items = $items | Where-Object { $_.productName -match 'Windows' } }
        else                        { $items = $items | Where-Object { $_.productName -notmatch 'Windows' } }
        $best = $items | Sort-Object unitPrice | Select-Object -First 1
        if ($best) { $price = [double]$best.unitPrice * (1 - $DiscountPercent / 100) }
    } catch {
        Write-Warning "Price lookup failed for $key : $($_.Exception.Message)"
    }
    $script:PriceCache[$key] = $price
    return $price
}

# ---------------------------------------------------------------- 0. Subscriptions (whole tenant by default)
$script:SubIds = $null
$subs = Invoke-Arg @"
resourcecontainers
| where type =~ 'microsoft.resources/subscriptions'
| project subscriptionId, name
"@
$subNames = @{}
foreach ($sb in $subs) { $subNames[$sb.subscriptionId] = $sb.name }
if ($SubscriptionNameContains) {
    $subs = @($subs | Where-Object { $_.name -like "*$SubscriptionNameContains*" })
    if (-not $subs) { throw "No subscriptions you can read have '$SubscriptionNameContains' in their name." }
    $script:SubIds = @($subs | ForEach-Object { $_.subscriptionId })
    Write-Output "Subscriptions in scope ($($subs.Count)): $(($subs | ForEach-Object { $_.name }) -join ', ')"
} else {
    Write-Output "Searching the whole tenant: $($subs.Count) subscriptions readable."
}
Write-Output "VDI filter: size $($VdiSkus -join ', ') in resource groups containing '$ResourceGroupNameContains'."

# ---------------------------------------------------------------- 1. CRGs and reservations
$regionList = ($Regions | ForEach-Object { "'$_'" }) -join ','

if (-not $CrgResourceIds -or $CrgResourceIds.Count -eq 0) {
    $crgs = Invoke-Arg @"
resources
| where type =~ 'microsoft.compute/capacityreservationgroups'
| where location in~ ($regionList)
| where id contains '$ResourceGroupNameContains'
| project id, name, location, subscriptionId, resourceGroup
"@
    $CrgResourceIds = @($crgs | Where-Object { $_ } | ForEach-Object { $_.id })
}
if (-not $CrgResourceIds) { throw "No capacity reservation groups found in $($Regions -join ', ')." }
Write-Output "CRGs in scope: $($CrgResourceIds.Count)"

$reservations = [System.Collections.Generic.List[object]]::new()
foreach ($crgId in $CrgResourceIds) {
    $crg = Invoke-ArmGet "$($crgId)?api-version=$ApiVersion"
    $list = Invoke-ArmGet "$crgId/capacityReservations?api-version=$ApiVersion"
    foreach ($r in $list.value) {
        $res = Invoke-ArmGet "$($r.id)?`$expand=instanceView&api-version=$ApiVersion"
        $zone      = if ($res.zones) { [string]$res.zones[0] } else { '' }
        # A reservation with no VMs returns null here; Windows PowerShell 5.1 would still run the loop once on $null
        $assoc     = @($res.properties.virtualMachinesAssociated | Where-Object { $_ -and $_.id } | ForEach-Object { $_.id.ToLower() })
        $allocated = @($res.properties.instanceView.utilizationInfo.virtualMachinesAllocated | Where-Object { $_ -and $_.id } | ForEach-Object { $_.id.ToLower() })
        $reserved  = [int]$res.sku.capacity
        $reservations.Add([pscustomobject]@{
            Region          = $crg.location.ToLower()
            CrgName         = $crg.name
            CrgId           = $crgId.ToLower()
            Reservation     = $res.name
            Sku             = $res.sku.name
            Zone            = $zone
            Reserved        = $reserved
            CurrentCapacity = [int]$res.properties.instanceView.utilizationInfo.currentCapacity
            Associated      = $assoc.Count
            Allocated       = $allocated.Count
            IdleSlots       = [math]::Max(0, $reserved - $allocated.Count)
            OverAssociated  = [math]::Max(0, $assoc.Count - $reserved)
            UtilisationPct  = if ($reserved) { [math]::Round(100 * $allocated.Count / $reserved, 1) } else { 0 }
            ProvisioningState = $res.properties.provisioningState
        })
    }
}

# ---------------------------------------------------------------- 2. VDI VMs
$skuList = ($VdiSkus | ForEach-Object { "'$_'" }) -join ','
$tagClause = "| where tostring(properties.hardwareProfile.vmSize) in~ ($skuList)"
if ($ResourceGroupNameContains) {
    $tagClause += "`n| where resourceGroup contains '$ResourceGroupNameContains'"
}
if ($VdiTagName) {
    $tagClause += "`n| where tostring(tags['$VdiTagName']) =~ '$VdiTagValue'"
}
$vms = Invoke-Arg @"
resources
| where type =~ 'microsoft.compute/virtualmachines'
| where location in~ ($regionList)
$tagClause
| extend sku   = tostring(properties.hardwareProfile.vmSize),
         zone  = tostring(zones[0]),
         crgId = tolower(tostring(properties.capacityReservation.capacityReservationGroup.id)),
         power = tostring(properties.extended.instanceView.powerState.code)
| project id = tolower(id), name, location = tolower(location), subscriptionId, resourceGroup, sku, zone, crgId, power
"@

if ($VdiNameRegex) { $vms = $vms | Where-Object { $_.name -match $VdiNameRegex } }

$knownCrgs = @{}
foreach ($id in $CrgResourceIds) { $knownCrgs[$id.ToLower()] = $true }

$vmReport = foreach ($v in $vms) {
    $running = $v.power -eq 'PowerState/running'
    $status = if ($v.crgId -and $knownCrgs.ContainsKey($v.crgId)) { 'InCRG' }
              elseif ($v.crgId)                                  { 'InOtherCRG' }
              elseif ($running)                                  { 'NotInCRG-Running' }
              else                                               { 'NotInCRG-Stopped' }
    [pscustomobject]@{
        Region   = $v.location
        Name     = $v.name
        Sku      = $v.sku
        Zone     = $v.zone
        Power    = ($v.power -replace 'PowerState/', '')
        Status   = $status
        CrgName  = if ($v.crgId) { ($v.crgId -split '/')[-1] } else { '' }
        Subscription  = $subNames[$v.subscriptionId]
        SubscriptionId = $v.subscriptionId
        ResourceGroup = $v.resourceGroup
        Id       = $v.id
    }
}
$vmReport = @($vmReport)

# ---------------------------------------------------------------- 3. Double-pay analysis per region|sku|zone
$gapReport = foreach ($g in ($reservations | Group-Object Region, Sku, Zone)) {
    $first    = $g.Group[0]
    $reserved = ($g.Group | Measure-Object Reserved  -Sum).Sum
    $alloc    = ($g.Group | Measure-Object Allocated -Sum).Sum
    $idle     = ($g.Group | Measure-Object IdleSlots -Sum).Sum
    $outside  = @($vmReport | Where-Object {
        $_.Region -eq $first.Region -and $_.Sku -eq $first.Sku -and $_.Zone -eq $first.Zone -and $_.Status -eq 'NotInCRG-Running' })
    $price    = Get-HourlyPrice -Region $first.Region -Sku $first.Sku
    $fillable = [math]::Min($idle, $outside.Count)
    [pscustomobject]@{
        Region              = $first.Region
        Sku                 = $first.Sku
        Zone                = if ($first.Zone) { $first.Zone } else { 'regional' }
        Reserved            = $reserved
        AllocatedInCrg      = $alloc
        IdleSlots           = $idle
        RunningOutsideCrg   = $outside.Count
        FixableNow          = $fillable
        HourlyPrice         = $price
        IdleCostPerMonth    = if ($null -ne $price) { [math]::Round($idle * $price * $HoursPerMonth, 0) } else { $null }
        AvoidableCostPerMonth = if ($null -ne $price) { [math]::Round($fillable * $price * $HoursPerMonth, 0) } else { $null }
    }
}
$gapReport = @($gapReport)

# ---------------------------------------------------------------- 4. North Europe cap
$capVms     = @($vmReport | Where-Object Region -eq $CapRegion)
$capRunning = @($capVms | Where-Object Power -eq 'running').Count
$capCount   = if ($CapMetric -eq 'Running') { $capRunning } else { $capVms.Count }
$capReserved = ($reservations | Where-Object Region -eq $CapRegion | Measure-Object Reserved -Sum).Sum
$capWarnAt  = [math]::Floor($CapLimit * $CapWarnPercent / 100)
$capStatus  = if ($capCount -gt $CapLimit) { 'BREACH' } elseif ($capCount -ge $capWarnAt) { 'WARNING' } else { 'OK' }
$capHeadroom = $CapLimit - $capCount

# ---------------------------------------------------------------- 5. Summary
$regionSummary = foreach ($rg in $Regions) {
    $rv = @($vmReport | Where-Object Region -eq $rg)
    $rr = @($reservations | Where-Object Region -eq $rg)
    $rgap = @($gapReport | Where-Object Region -eq $rg)
    [pscustomobject]@{
        Region            = $rg
        Reserved          = ($rr | Measure-Object Reserved -Sum).Sum
        VdiTotal          = $rv.Count
        VdiInCrg          = @($rv | Where-Object Status -eq 'InCRG').Count
        RunningOutsideCrg = @($rv | Where-Object Status -eq 'NotInCRG-Running').Count
        StoppedOutsideCrg = @($rv | Where-Object Status -eq 'NotInCRG-Stopped').Count
        IdleSlots         = ($rr | Measure-Object IdleSlots -Sum).Sum
        IdleCostPerMonth  = ($rgap | Measure-Object IdleCostPerMonth -Sum).Sum
        AvoidablePerMonth = ($rgap | Measure-Object AvoidableCostPerMonth -Sum).Sum
    }
}
$regionSummary = @($regionSummary)

$totalAvoidable = ($regionSummary | Measure-Object AvoidablePerMonth -Sum).Sum
$totalIdle      = ($regionSummary | Measure-Object IdleCostPerMonth -Sum).Sum

Write-Output "`n=== Region summary ==="
$regionSummary | Format-Table -AutoSize | Out-String -Width 200 | Write-Output
Write-Output "=== SKU / zone gaps ==="
$gapReport | Format-Table -AutoSize | Out-String -Width 250 | Write-Output
Write-Output ("=== {0} cap: {1}/{2} ({3}) status={4}, headroom={5}, reserved={6} ===" -f `
    $CapRegion, $capCount, $CapLimit, $CapMetric, $capStatus, $capHeadroom, $capReserved)
Write-Output ("Idle reserved capacity: ~{0} {1}/month. Avoidable by moving running VDIs into the CRG: ~{0} {2}/month." -f `
    $Currency, [math]::Round([double]$totalIdle, 0), [math]::Round([double]$totalAvoidable, 0))
if ($capReserved -gt $CapLimit) {
    Write-Warning "Reserved quantity in $CapRegion ($capReserved) is above the cap ($CapLimit)."
}

# ---------------------------------------------------------------- 6. CSV output
New-Item -ItemType Directory -Path $OutputFolder -Force | Out-Null
$stamp = $RunTime.ToString('yyyy-MM-dd_HHmm')

$capRow = [pscustomobject]@{
    RunTime       = $RunTime.ToString('yyyy-MM-dd HH:mm')
    Region        = $CapRegion
    Sku           = ($VdiSkus -join ';')
    Metric        = $CapMetric
    RunningVdi    = $capRunning
    TotalVdi      = $capVms.Count
    CountedVdi    = $capCount
    Cap           = $CapLimit
    Headroom      = $capHeadroom
    PctOfCap      = [math]::Round(100 * $capCount / $CapLimit, 1)
    Status        = $capStatus
    ReservedInRegion = $capReserved
}

$outputs = [ordered]@{
    "cap-check_$stamp.csv"    = @($capRow)
    "summary_$stamp.csv"      = $regionSummary
    "sku-gaps_$stamp.csv"     = $gapReport
    "reservations_$stamp.csv" = $reservations
    "vdi-vms_$stamp.csv"      = $vmReport
}
foreach ($f in $outputs.Keys) {
    $path = Join-Path $OutputFolder $f
    $outputs[$f] | Export-Csv -Path $path -NoTypeInformation -Encoding utf8
    Write-Output "Wrote $path"
}
