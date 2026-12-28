# Deletes the entire K8SSEPRG resource group and all VMs, disks, IPs, and VNets inside it.

$ErrorActionPreference = "Stop"
$RG = "K8SSEPRG"

Write-Host "==> Deleting resource group $RG and all its resources..." -ForegroundColor Yellow
az group delete --name $RG --yes --no-wait

if ($LASTEXITCODE -eq 0) {
    Write-Host "Deletion started in background. Run 'az group exists -n $RG' to confirm removal." -ForegroundColor Green
} else {
    throw "Failed to initiate resource group deletion."
}