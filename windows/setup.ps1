#requires -Version 7.4
param(
    [ValidatePattern('^[a-z0-9]{4}$')][string]$suffix = 'w8k3',
    [string]$location = 'centralus'
)

$ErrorActionPreference = 'Stop'
$group = 'rg-aks-smb-kerberos-win'
$cluster = 'akssmbkerberoswin'
$storage = "stakswin$suffix"
$vault = "kvakssmbwin$suffix"
$vnet = 'vnet-smb-win'
$dc = 'smbdc'
$dcIp = '10.60.1.4'
$domain = 'smbdemo.test'
$netbios = 'SMBDEMO'
$share = 'smb-demo'
$operator = az ad signed-in-user show --query id -o tsv
$cloud = az cloud show --query name -o tsv
if (-not $operator -or $cloud -ne 'AzureCloud') {
    Write-Error 'Sign in as an Azure CLI user in Azure public cloud before deploying this lab.'
}

# create a separate network with outbound access for the private domain controller
az group create -n $group -l $location
az network vnet create -g $group -n $vnet --address-prefixes 10.60.0.0/16
az network public-ip create -g $group -n pip-dc-egress --sku Standard
az network nat gateway create -g $group -n nat-dc --public-ip-addresses pip-dc-egress
az network vnet subnet create -g $group --vnet-name $vnet -n aks --address-prefixes 10.60.0.0/24
az network vnet subnet create -g $group --vnet-name $vnet -n domain --address-prefixes 10.60.1.0/24 --nat-gateway nat-dc
az network vnet subnet create -g $group --vnet-name $vnet -n endpoints --address-prefixes 10.60.2.0/24
$subnetId = az network vnet subnet show -g $group --vnet-name $vnet -n aks --query id -o tsv

# create the storage account and vault, reachable only through private endpoints
$storageId = az storage account create -g $group -n $storage --sku Standard_LRS --kind StorageV2 `
    --public-network-access Disabled --allow-shared-key-access false --query id -o tsv
az storage share-rm create -g $group --storage-account $storage -n $share -q 5 --enabled-protocols SMB
az rest -m put -u "$storageId/fileServices/default?api-version=2025-06-01" --body '@.\smb-security.json'
$vaultId = az keyvault create -g $group -n $vault --enable-rbac-authorization false `
    --public-network-access Disabled --query id -o tsv

foreach ($service in @('file', 'vault')) {
    $target = if ($service -eq 'file') { $storageId } else { $vaultId }
    $zone = if ($service -eq 'file') { 'privatelink.file.core.windows.net' } else { 'privatelink.vaultcore.azure.net' }
    $zoneId = az network private-dns zone create -g $group -n $zone --query id -o tsv
    az network private-dns link vnet create -g $group -z $zone -n lab --virtual-network $vnet --registration-enabled false
    az network private-endpoint create -g $group -n "pe-$service" --vnet-name $vnet --subnet endpoints `
        --private-connection-resource-id $target --group-id $service --connection-name $service
    az network private-endpoint dns-zone-group create -g $group --endpoint-name "pe-$service" -n default `
        --private-dns-zone $zoneId --zone-name $service
}

# promote the private VM, then point the lab network at its DNS server
$dcPassword = "Aa1!$([guid]::NewGuid().ToString('N'))"
az vm create -g $group -n $dc --image MicrosoftWindowsServer:WindowsServer:2025-datacenter-azure-edition:latest `
    --size Standard_D2s_v5 --vnet-name $vnet --subnet domain --private-ip-address $dcIp `
    --public-ip-address '""' --nsg-rule NONE --assign-identity --admin-username labadmin --admin-password $dcPassword
$dcPrincipal = az vm show -g $group -n $dc --query identity.principalId -o tsv
az role assignment create --assignee-object-id $dcPrincipal --assignee-principal-type ServicePrincipal `
    --role 'Storage Account Contributor' --scope $storageId
az role assignment create --assignee-object-id $dcPrincipal --assignee-principal-type ServicePrincipal `
    --role 'Storage File Data Privileged Contributor' --scope $storageId
az keyvault set-policy -g $group -n $vault --object-id $dcPrincipal --secret-permissions set

$promotion = az vm run-command invoke -g $group -n $dc --command-id RunPowerShellScript `
    --scripts '@.\domain.ps1' --parameters "domain=$domain" "netbios=$netbios" --query 'value[].message' -o tsv
$promotion
if ("$promotion" -notmatch 'DOMAIN_RESTART_READY') { Write-Error 'AD DS promotion did not complete.' }
az vm restart -g $group -n $dc

$directory = az vm run-command invoke -g $group -n $dc --command-id RunPowerShellScript `
    --scripts '@.\configure-domain.ps1' --parameters "domain=$domain" "netbios=$netbios" "storageId=$storageId" `
    "storage=$storage" "vault=$vault" "share=$share" --query 'value[].message' -o tsv
$directory
if ("$directory" -notmatch 'DOMAIN_READY:(?<guid>[a-f0-9-]+):(?<sid>S-1-[\d-]+)') {
    Write-Error 'AD DS storage registration or gMSA configuration did not complete.'
}
$domainGuid = $Matches.guid
$domainSid = $Matches.sid
az network vnet update -g $group -n $vnet --dns-servers $dcIp

# create a new AKS cluster and a FIPS-enabled Windows workload pool
$windowsPassword = "Aa1!$([guid]::NewGuid().ToString('N'))"
az aks create -g $group -n $cluster -l $location -c 1 --node-vm-size Standard_D4s_v5 `
    --network-plugin azure --vnet-subnet-id $subnetId --enable-managed-identity --enable-aad --enable-azure-rbac `
    --disable-local-accounts --tier free --no-ssh-key --windows-admin-username labadmin --windows-admin-password $windowsPassword `
    --enable-windows-gmsa --gmsa-dns-server $dcIp --gmsa-root-domain-name $domain
az aks nodepool add -g $group --cluster-name $cluster -n winfip --os-type Windows --os-sku Windows2025 `
    --enable-fips-image -c 1 --node-vm-size Standard_D4s_v5 --vnet-subnet-id $subnetId
if ($LASTEXITCODE -ne 0) { Write-Error 'The Windows FIPS node pool was not created.' }
$aks = az aks show -g $group -n $cluster | ConvertFrom-Json
$kubelet = $aks.identityProfile.kubeletidentity.objectId
az keyvault set-policy -g $group -n $vault --object-id $kubelet --secret-permissions get
az role assignment create --assignee-object-id $operator --assignee-principal-type User `
    --role 'Azure Kubernetes Service RBAC Cluster Admin' --scope $aks.id

# deploy the credential spec and direct-UNC sample to the new cluster only
az aks get-credentials -g $group -n $cluster --overwrite-existing
if ((kubectl config current-context) -ne $cluster) { Write-Error "Expected Kubernetes context $cluster." }
kubelogin convert-kubeconfig --context $cluster -l azurecli
$deadline = (Get-Date).AddMinutes(10)
do {
    $allowed = kubectl --request-timeout=15s auth can-i create namespaces
    if ($allowed -contains 'yes') { break }
    Start-Sleep -Seconds 10
} while ((Get-Date) -lt $deadline)
if ($allowed -notcontains 'yes') { Write-Error 'AKS admin role has not propagated.' }

kubectl apply -f .\k8s\namespace.yaml -f .\k8s\role.yaml -f .\k8s\rolebinding.yaml
(Get-Content -Raw .\k8s\gmsa.yaml).Replace('__DOMAIN__', $domain).Replace('__NETBIOS__', $netbios).
    Replace('__GUID__', $domainGuid).Replace('__SID__', $domainSid).
    Replace('__KUBELET__', $kubelet).Replace('__VAULT__', $vault) | kubectl apply -f -
kubectl -n windows-gmsa-webhook-system rollout status deployment/windows-gmsa-webhook-controller-manager --timeout=5m
if ($LASTEXITCODE -ne 0) { Write-Error 'The AKS gMSA admission webhook is not ready.' }
(Get-Content -Raw .\k8s\pod.yaml).Replace('__STORAGE__', $storage) | kubectl apply -f -
