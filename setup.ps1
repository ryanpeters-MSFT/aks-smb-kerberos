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

$privateIp = az network private-dns record-set a show -g $group -z $zone -n $storage --query 'aRecords[0].ipv4Address' -o tsv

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
kubectl -n kube-system get daemonset csi-azurefile-node -o 'custom-columns=NAME:.metadata.name,IMAGE:.spec.template.spec.containers[*].image'
$pv = (Get-Content -Raw .\k8s\pv.yaml).
    Replace('__GROUP__', $group).
    Replace('__STORAGE__', $storage).
    Replace('__SERVER__', $server)

$pv | kubectl apply -f -
kubectl apply -f .\k8s\pvc.yaml -f .\k8s\pod.yaml

# verify the private address, the FIPS kernel flag, and an actual Kerberos SMB mount
kubectl -n smb wait --for=condition=Ready pod/smb-demo --timeout=10m
kubectl -n smb get pvc,pod -o wide

$fips = kubectl -n smb exec smb-demo -- cat /proc/sys/crypto/fips_enabled
$dns = kubectl -n smb exec smb-demo -- nslookup -type=A "$server."

# test dns
$dns
$mount = kubectl -n smb exec smb-demo -- cat /proc/mounts | Select-String ' /mnt/azure cifs '

# test mount
$mount

$ipPattern = [regex]::Escape([string]$privateIp)
$privateDns = $privateIp -and "$dns" -match "(?<![\d.])$ipPattern(?![\d.])"
$kerberosMount = $privateIp -and "$mount" -match ',sec=krb5,' -and "$mount" -match ",addr=$ipPattern,"

# write a unique marker, replace the pod, and verify the data survived the remount
$marker = "kerberos-smb-$([guid]::NewGuid())"
$oldUid = kubectl -n smb get pod smb-demo -o 'jsonpath={.metadata.uid}'
kubectl -n smb exec smb-demo -- sh -c "echo $marker > /mnt/azure/poc.txt"

# recreate only the pod, leaving the PVC and share intact
kubectl -n smb delete pod smb-demo --timeout=2m
kubectl apply -f .\k8s\pod.yaml
kubectl -n smb wait --for=condition=Ready pod/smb-demo --timeout=10m

# confirm a different pod UID and read back the original marker from the share
$newUid = kubectl -n smb get pod smb-demo -o 'jsonpath={.metadata.uid}'
$actual = kubectl -n smb exec smb-demo -- cat /mnt/azure/poc.txt
$persisted = $oldUid -and $newUid -and $newUid -ne $oldUid -and $actual -eq $marker

if ($fips -ne '1' -or -not ($privateDns -and $kerberosMount -and $persisted)) {
    Write-Warning "Smoke test failed: FIPS=$fips; private DNS=$privateDns; Kerberos mount=$kerberosMount; persistence=$persisted."
} else {
    Write-Output "PASS: FIPS enabled, CIFS with sec=krb5 over $privateIp, and $actual survived pod replacement."
}