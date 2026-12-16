param([string]$domain, [string]$netbios, [string]$storageId, [string]$storage, [string]$vault, [string]$share)

$ErrorActionPreference = 'Stop'

# get tokens for the private domain controller's managed identity
function Get-Token($resource) {
    $encoded = [uri]::EscapeDataString($resource)
    (Invoke-RestMethod -Headers @{Metadata = 'true'} -Uri `
        "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=$encoded").access_token
}

# allow time for AD services after the reboot and for Azure role propagation
$deadline = (Get-Date).AddMinutes(15)
do {
    try {
        $ad = Get-ADDomain -Identity $domain
        $arm = @{Authorization = "Bearer $(Get-Token 'https://management.azure.com/')"}
        $accountUri = "https://management.azure.com${storageId}"
        $keys = Invoke-RestMethod -Method Post -Headers $arm -ContentType 'application/json' `
            -Uri "$accountUri/regenerateKey?api-version=2025-06-01" -Body '{"keyName":"kerb1"}'
        break
    }
    catch {
        if ((Get-Date) -ge $deadline) { throw }
        Write-Warning "Waiting for AD DS and storage access: $($_.Exception.Message)"
        Start-Sleep -Seconds 15
    }
} while ($true)

# configure the single-DC lab domain and create the gMSA bootstrap user
Set-DnsServerForwarder -IPAddress 168.63.129.16
Add-KdsRootKey -EffectiveTime ((Get-Date).AddHours(-10)) | Out-Null
$password = "Aa1!$([guid]::NewGuid().ToString('N'))"
$bootstrap = New-ADUser -Name gmsa-bootstrap -Enabled $true -PasswordNeverExpires $true -PassThru `
    -AccountPassword (ConvertTo-SecureString $password -AsPlainText -Force)
New-ADServiceAccount -Name smbapp -DNSHostName "smbapp.$domain" -KerberosEncryptionType AES256 `
    -PrincipalsAllowedToRetrieveManagedPassword $bootstrap

$vaultHeaders = @{Authorization = "Bearer $(Get-Token 'https://vault.azure.net')"}
$secret = @{value = "$domain\gmsa-bootstrap`:$password"} | ConvertTo-Json -Compress
Invoke-RestMethod -Method Put -Headers $vaultHeaders -ContentType 'application/json' `
    -Uri "https://$vault.vault.azure.net/secrets/GMSADomainUserCred?api-version=7.4" -Body $secret | Out-Null

# register the Azure Files service principal in AD DS using its Kerberos key, not an SMB access key
$serverName = "$storage.file.core.windows.net"
$spn = "cifs/$serverName"
$key = ($keys.keys | Where-Object keyName -eq 'kerb1').value
if (-not $key) { Write-Error 'Azure did not return the storage service Kerberos key.' }
$computer = New-ADComputer -Name $storage -SamAccountName "$storage$" -Enabled $true -PassThru `
    -ServicePrincipalNames $spn -KerberosEncryptionType AES256 `
    -AccountPassword (ConvertTo-SecureString $key -AsPlainText -Force)
$body = @{properties = @{azureFilesIdentityBasedAuthentication = @{
    directoryServiceOptions = 'AD'
    defaultSharePermission = 'StorageFileDataSmbShareContributor'
    activeDirectoryProperties = @{
        domainName = $domain
        netBiosDomainName = $netbios
        forestName = $ad.Forest
        domainGuid = "$($ad.ObjectGuid)"
        domainSid = "$($ad.DomainSID)"
        azureStorageSid = "$($computer.SID)"
        samAccountName = $storage
        accountType = 'Computer'
    }
}}} | ConvertTo-Json -Depth 6
Invoke-RestMethod -Method Patch -Headers $arm -ContentType 'application/json' `
    -Uri "${accountUri}?api-version=2025-06-01" -Body $body | Out-Null

# grant the gMSA file access to the demo directory using an Entra-authorized FileREST request
$gmsaSid = (Get-ADServiceAccount smbapp).SID
$headers = @{
    Authorization = "Bearer $(Get-Token 'https://storage.azure.com/')"
    'x-ms-version' = '2025-05-05'
    'x-ms-date' = [DateTime]::UtcNow.ToString('R')
    'x-ms-file-request-intent' = 'backup'
    'x-ms-file-permission' = "O:BAG:BAD:P(A;OICI;FA;;;BA)(A;OICI;FA;;;SY)(A;OICI;0x1301bf;;;$gmsaSid)"
}
Invoke-RestMethod -Method Put -Headers $headers -Uri "https://$serverName/$share/app?restype=directory" | Out-Null
Write-Output "DOMAIN_READY:$($ad.ObjectGuid):$($ad.DomainSID)"
