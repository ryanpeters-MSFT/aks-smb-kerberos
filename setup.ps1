#requires -Version 7.4
param(
    [ValidatePattern('^[a-z0-9]{4}$')][string]$suffix = 'q7m4',
    [string]$location = 'centralus'
)

$ErrorActionPreference = 'Stop'
$group = 'rg-aks-smb-kerberos'
$cluster = 'akssmbkerberos'
$storage = "stakssmbkrb$suffix"
$vnet = 'vnet-aks-smb'
$endpoint = 'pe-azurefiles'

# check the tools and Azure sign-in
Get-Command az, kubectl, kubelogin | Out-Null
$userId = az ad signed-in-user show --query id -o tsv
$storageSuffix = az cloud show --query suffixes.storageEndpoint -o tsv
$zone = "privatelink.file.$storageSuffix"
$server = "$storage.file.$storageSuffix"

# create the resource group and virtual network
az group create -n $group -l $location

# omit inline subnets so a rerun preserves existing subnets
az network vnet create -g $group -n $vnet -l $location --address-prefixes 10.40.0.0/16
az network vnet subnet create -g $group --vnet-name $vnet -n aks --address-prefixes 10.40.0.0/24 --default-outbound-access false
az network vnet subnet create -g $group --vnet-name $vnet -n endpoints --address-prefixes 10.40.1.0/24 --private-endpoint-network-policies Disabled

$subnetId = az network vnet subnet show -g $group --vnet-name $vnet -n aks --query id -o tsv

# create the keyless SMB share
$storageId = az storage account create -g $group -n $storage -l $location --sku Standard_LRS `
    --kind StorageV2 --public-network-access Disabled --allow-shared-key-access false `
    --enable-smb-oauth true --query id -o tsv

# exclude NTLMv2 to block storage account key mounts; managed identity only needs Kerberos to be allowed
# see https://learn.microsoft.com/azure/storage/files/files-smb-protocol#smb-security-settings
# az storage account file-service-properties update sent empty NFS settings and Azure returned InvalidXmlDocument
# use az rest to send only the SMB security and share soft-delete settings to ARM
az rest -m put -u "$storageId/fileServices/default?api-version=2025-06-01" --body '@.\smb-security.json'
az storage share-rm create -g $group --storage-account $storage -n smb-demo -q 5 --enabled-protocols SMB

# connect the share to the virtual network and verify private DNS
az network private-endpoint create -g $group -n $endpoint --vnet-name $vnet --subnet endpoints --private-connection-resource-id $storageId --group-id file --connection-name azurefiles
az resource create -g $group -n $zone -l global --resource-type Microsoft.Network/privateDnsZones --api-version 2024-06-01 --properties '{}'
az network private-dns link vnet create -g $group -z $zone -n aks --virtual-network $vnet --registration-enabled false
az network private-endpoint dns-zone-group create -g $group --endpoint-name $endpoint -n default --private-dns-zone $zone --zone-name file

# create the FIPS cluster
az aks create -g $group -n $cluster -l $location -c 1 `
    --nodepool-name fips --node-vm-size Standard_D4s_v5 --os-sku Ubuntu2204 --enable-fips-image `
    --network-plugin azure --network-plugin-mode overlay --vnet-subnet-id $subnetId `
    --enable-managed-identity --enable-aad --enable-azure-rbac --disable-local-accounts `
    --tier free --no-ssh-key

$aks = az aks show -g $group -n $cluster | ConvertFrom-Json

# grant the kubelet share access and the operator cluster access
az role assignment create --assignee-object-id $aks.identityProfile.kubeletidentity.objectId --assignee-principal-type ServicePrincipal --role 'Storage File Data SMB MI Admin' --scope $storageId
az role assignment create --assignee-object-id $userId --assignee-principal-type User --role 'Azure Kubernetes Service RBAC Cluster Admin' --scope $aks.id

# merge into your usual kubeconfig
az aks get-credentials -g $group -n $cluster --overwrite-existing
kubelogin convert-kubeconfig --context $cluster -l azurecli

# check the cluster-wide RBAC grant in an existing namespace
$deadline = (Get-Date).AddMinutes(10)
do {
    $allowed = kubectl -n default --request-timeout=15s auth can-i get persistentvolumeclaims 2>&1
    if ($allowed -contains 'yes') { break }
    Start-Sleep -Seconds 10
} while ((Get-Date) -lt $deadline)
if ($allowed -notcontains 'yes') { Write-Warning "AKS RBAC propagation not confirmed: $allowed" }

# deploy the sample workload
kubectl apply -f .\k8s\namespace.yaml
$pv = (Get-Content -Raw .\k8s\pv.yaml).
    Replace('__GROUP__', $group).
    Replace('__STORAGE__', $storage).
    Replace('__SERVER__', $server)

$pv | kubectl apply -f -
kubectl apply -f .\k8s\pvc.yaml -f .\k8s\pod.yaml