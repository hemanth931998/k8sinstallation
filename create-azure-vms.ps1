# Creates 3 Ubuntu 22.04 VMs for a kubeadm Kubernetes lab within Azure Free Trial's 4-vCPU regional quota:
#   - K8SMasterNode  : 2 vCPUs (10.0.1.4)
#   - K8SWorkerNode1 : 1 vCPU  (10.0.1.5) - Standard_A1_v2
#   - K8SWorkerNode2 : 1 vCPU  (10.0.1.6) - Standard_A1_v2

param(
    [string]$Location   = "denmarkeast",
    [string]$MasterSize = "Standard_D2s_v5",
    [string]$WorkerSize = "Standard_A1_v2"
)

$ErrorActionPreference = "Stop"

# ---------- Settings ----------
$RG           = "K8SSEPRG"
$VNet         = "K8SvNET"
$VNetPrefix   = "10.0.0.0/16"
$Subnet       = "K8SSubnet"
$SubnetPrefix = "10.0.1.0/24"
$NSG          = "K8SNSG"
$Image        = "Canonical:0001-com-ubuntu-server-jammy:22_04-lts:latest"
$AdminUser    = "devopsuser"

$VMs = @(
    @{ Name = "K8SMasterNode";  IP = "10.0.1.4"; Size = $MasterSize },
    @{ Name = "K8SWorkerNode1"; IP = "10.0.1.5"; Size = $WorkerSize },
    @{ Name = "K8SWorkerNode2"; IP = "10.0.1.6"; Size = $WorkerSize }
)

function Test-Az($step) {
    if ($LASTEXITCODE -ne 0) { throw "Step failed: $step" }
}

function Get-DiskArgs($loc, $size) {
    $sku = az vm list-skus -l $loc --size $size --resource-type virtualMachines -o json | ConvertFrom-Json
    if (-not $sku -or @($sku).Count -eq 0) {
        throw "$size is not offered to your subscription in $loc."
    }
    $locRestricted = @($sku)[0].restrictions | Where-Object { $_.type -eq 'Location' }
    if ($locRestricted) {
        throw "$size is restricted at the region level in $loc."
    }
    $controllers = (@($sku)[0].capabilities | Where-Object { $_.name -eq 'DiskControllerTypes' }).value
    if ($controllers -eq 'NVMe') {
        return @('--disk-controller-type', 'NVMe')
    }
    return @()
}

Write-Host "==> 0. Verifying VM sizes ($MasterSize & $WorkerSize) in $Location" -ForegroundColor Cyan
$MasterDiskArgs = Get-DiskArgs $Location $MasterSize
$WorkerDiskArgs = Get-DiskArgs $Location $WorkerSize
Write-Host "    SKUs verified."

Write-Host "==> 1. Resource group $RG ($Location)" -ForegroundColor Cyan
az group create --name $RG --location $Location -o table
Test-Az "resource group"

Write-Host "==> 2. VNet $VNet ($VNetPrefix) with subnet $Subnet ($SubnetPrefix)" -ForegroundColor Cyan
az network vnet create --resource-group $RG --name $VNet --address-prefix $VNetPrefix `
    --subnet-name $Subnet --subnet-prefix $SubnetPrefix -o table
Test-Az "vnet"

Write-Host "==> 3. NSG $NSG (SSH, API server, NodePorts) attached to the subnet" -ForegroundColor Cyan
az network nsg create --resource-group $RG --name $NSG -o none
Test-Az "nsg"
az network nsg rule create -g $RG --nsg-name $NSG -n Allow-SSH --priority 100 `
    --access Allow --protocol Tcp --direction Inbound --destination-port-ranges 22 -o none
Test-Az "nsg rule SSH"
az network nsg rule create -g $RG --nsg-name $NSG -n Allow-K8S-API --priority 110 `
    --access Allow --protocol Tcp --direction Inbound --destination-port-ranges 6443 -o none
Test-Az "nsg rule 6443"
az network nsg rule create -g $RG --nsg-name $NSG -n Allow-NodePorts --priority 120 `
    --access Allow --protocol Tcp --direction Inbound --destination-port-ranges 30000-32767 -o none
Test-Az "nsg rule NodePorts"
az network vnet subnet update -g $RG --vnet-name $VNet -n $Subnet --network-security-group $NSG -o none
Test-Az "attach nsg to subnet"

Write-Host "==> 4. Public IPs and NICs (fixed private IPs)" -ForegroundColor Cyan
foreach ($vm in $VMs) {
    $name = $vm.Name
    az network public-ip create -g $RG -n "$name-pip" --sku Standard -o none
    Test-Az "public ip $name"
    az network nic create -g $RG -n "$name-nic" --vnet-name $VNet --subnet $Subnet `
        --private-ip-address $vm.IP --public-ip-address "$name-pip" -o none
    Test-Az "nic $name"
    Write-Host "    $name-nic  private IP $($vm.IP)"
}

Write-Host "==> 5. Creating VMs (in parallel)" -ForegroundColor Cyan
foreach ($vm in $VMs) {
    $name = $vm.Name
    $size = $vm.Size
    $diskArgs = if ($size -eq $MasterSize) { $MasterDiskArgs } else { $WorkerDiskArgs }

    az vm create --resource-group $RG --name $name --image $Image --size $size `
        --admin-username $AdminUser --generate-ssh-keys `
        --nics "$name-nic" --os-disk-size-gb 30 @diskArgs --no-wait
    Test-Az "vm $name"
}

foreach ($vm in $VMs) {
    az vm wait --resource-group $RG --name $vm.Name --created
    Test-Az "wait $($vm.Name)"
    Write-Host "    $($vm.Name) created"
}

Write-Host ""
Write-Host "==> Done. VM IP addresses:" -ForegroundColor Green
az vm list-ip-addresses --resource-group $RG `
    --query '[].{VM:virtualMachine.name, PrivateIP:virtualMachine.network.privateIpAddresses[0], PublicIP:virtualMachine.network.publicIpAddresses[0].ipAddress}' `
    -o table

Write-Host ""
Write-Host "Connect:   ssh $AdminUser@<PublicIP>      (key: $env:USERPROFILE\.ssh\id_rsa)"
Write-Host "Stop VMs:  az vm deallocate -g $RG -n K8SMasterNode --no-wait   (repeat for K8SWorkerNode1 & 2)"
Write-Host "Delete:    .\delete-azure-vms.ps1"
