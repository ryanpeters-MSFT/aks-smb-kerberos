#requires -Version 7.4

$ErrorActionPreference = 'Stop'
$cluster = 'akssmbkerberoswin'
if ((kubectl config current-context) -ne $cluster) { Write-Error "Select Kubernetes context $cluster." }

# show the Windows node pool and wait for the test pod
$pool = az aks nodepool show -g rg-aks-smb-kerberos-win --cluster-name $cluster -n winfip `
    --query '{os:osSku,fips:enableFips,nodeImage:nodeImageVersion}' -o json | ConvertFrom-Json
$pool
if ($pool.os -ne 'Windows2025' -or $pool.fips -ne $true) { Write-Error 'Expected a Windows Server 2025 FIPS node pool.' }
kubectl -n smb-win wait --for=condition=Ready pod/smb-win --timeout=10m
if ($LASTEXITCODE -ne 0) { Write-Error 'The Windows sample Pod is not ready.' }
kubectl -n smb-win get pod smb-win -o wide

# run ordinary file I/O inside the container, then look for the CIFS ticket from that connection
$code = @'
$ErrorActionPreference = 'Stop'
$path = $env:APP_DATA_PATH
$serverName = ($path -split '\\')[2]
$marker = [guid]::NewGuid().ToString()
$file = Join-Path $path "poc-$marker.txt"
Write-Output "UNC path: $path"
[IO.File]::WriteAllText($file, $marker)
try {
    $actual = [IO.File]::ReadAllText($file)
    Write-Output "Read marker: $actual"
    $tickets = klist
    $tickets
    if ($actual -ne $marker -or
        "$tickets" -notmatch "Client:\s+smbapp\$" -or
        "$tickets" -notmatch "Server:\s+cifs/$([regex]::Escape($serverName))\s+@") {
        Write-Error 'The file read-back or gMSA Kerberos ticket did not verify.'
    }
}
finally { Remove-Item -LiteralPath $file }
Write-Output 'PASS: Windows Pod read and wrote the Azure Files UNC path using gMSA Kerberos.'
'@
$encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($code))
kubectl -n smb-win exec smb-win -- powershell.exe -NoProfile -EncodedCommand $encoded
exit $LASTEXITCODE
