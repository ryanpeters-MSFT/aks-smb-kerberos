#requires -Version 7.4

$cluster = 'akssmbkerberos'
$context = kubectl config current-context
if ($context -ne $cluster) {
    Write-Warning "Select the $cluster Kubernetes context before running this test (current: $context)."
    exit 1
}

# check the node's FIPS flag and look for sec=krb5 in the live CIFS mount
$fips = kubectl -n smb exec smb-demo -- cat /proc/sys/crypto/fips_enabled
$mount = kubectl -n smb exec smb-demo -- cat /proc/mounts | Select-String ' /mnt/azure cifs '

Write-Output "FIPS kernel flag: $fips"
Write-Output 'CIFS mount for /mnt/azure:'
$mount.Line

$kerberosMount = $mount.Line -match ',sec=krb5(?:,| )'

# write a unique marker to the share so a stale file cannot pass the test
$marker = "kerberos-smb-$([guid]::NewGuid())"
$oldUid = kubectl -n smb get pod smb-demo -o 'jsonpath={.metadata.uid}'
kubectl -n smb exec smb-demo -- sh -c "echo $marker > /mnt/azure/poc.txt"

# replace only the pod, leaving the PVC and share intact
kubectl -n smb delete pod smb-demo --timeout=2m
kubectl apply -f .\k8s\pod.yaml
kubectl -n smb wait --for=condition=Ready pod/smb-demo --timeout=10m

# confirm a different pod UID and read back the original marker
$newUid = kubectl -n smb get pod smb-demo -o 'jsonpath={.metadata.uid}'
$actual = kubectl -n smb exec smb-demo -- cat /mnt/azure/poc.txt
$persisted = $oldUid -and $newUid -and $newUid -ne $oldUid -and $actual -eq $marker

if ($fips -ne '1' -or -not ($kerberosMount -and $persisted)) {
    Write-Warning "Smoke test failed: FIPS=$fips; Kerberos mount=$kerberosMount; persistence=$persisted."
    exit 1
}

Write-Output "PASS: FIPS enabled, CIFS with sec=krb5, and $actual survived pod replacement."
