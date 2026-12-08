# CRG / ODCR report for Alstom VDI

Covers the North Europe, Brazil South and East US capacity reservation groups.
The whole tenant is searched, but only CRGs and VDIs whose resource group or name contains **07839** are used. VDI means any VM of size **Standard_NV12ads_A10_v5** (NVadsA10_v5, 12 vCPU).

| File | What it does |
|---|---|
| `Invoke-CrgVdiReport.ps1` | Pulls CRG and VDI data and writes CSV files. Read-only: it never changes a VM or CRG. |
| `crg-vdi-queries.kql` | The same checks as Resource Graph queries, for quick looks in the portal. |

## How to run

In Azure Cloud Shell (PowerShell), or on any machine with PowerShell 7 and the Az modules:

```powershell
./Invoke-CrgVdiReport.ps1 -OutputFolder ./crg-report
```

You need the **Reader** role on the subscriptions that hold the CRGs and the 07839 resource groups. The script prints how many subscriptions it can read. Useful options:

- `-ResourceGroupNameContains 07839`: the default resource group filter
- `-SubscriptionNameContains <text>`: optional, limits the search to matching subscriptions

- `-DiscountPercent 20`: your EA/MCA discount, so the costs are closer to the invoice
- `-Currency USD`: the default is EUR
- `-CrgResourceIds`: list specific CRGs. Leave it out to find every CRG in the three regions

## CSV files written

| File | Contents |
|---|---|
| `cap-check_<date>.csv` | North Europe: running A10 VDIs vs the 1005 cap, headroom, % of cap, OK / WARNING (95%) / BREACH |
| `summary_<date>.csv` | Per region: reserved, VDI total, in CRG, running outside CRG, idle slots, monthly cost |
| `sku-gaps_<date>.csv` | Per region + size + zone: reserved, allocated, idle slots, running outside, avoidable cost |
| `reservations_<date>.csv` | Every capacity reservation with its utilisation |
| `vdi-vms_<date>.csv` | Every A10 VDI: region, zone, power state, status (InCRG / NotInCRG-Running / NotInCRG-Stopped), CRG name |

## How the double-pay figure works

A capacity reservation is billed at the pay-as-you-go rate for every reserved slot, whether a VM uses it or not.
A VDI running **outside** the CRG is billed again on top. The script matches the two on **region + VM size + zone**:

- **IdleSlots**: reserved minus VMs actually allocated in the reservation
- **RunningOutsideCrg**: running VDIs of the same size and zone that are not in a CRG
- **FixableNow**: the smaller of the two numbers above, i.e. how many VMs could fill the idle slots
- **AvoidableCostPerMonth**: FixableNow × hourly price × 730

Prices come from the public Azure retail price API, using the base (Linux) compute rate, because AVD normally uses Windows licence rights.

## North Europe cap

Only **running** A10 VDIs in North Europe count against 1005. The status is WARNING at 955 or more and BREACH above 1005.
The script also warns if the reserved quantity in North Europe is above 1005.
