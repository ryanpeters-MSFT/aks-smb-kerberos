param([string]$domain, [string]$netbios)

$ErrorActionPreference = 'Stop'
Install-WindowsFeature AD-Domain-Services -IncludeManagementTools | Out-Null
$recovery = ConvertTo-SecureString "Aa1!$([guid]::NewGuid().ToString('N'))" -AsPlainText -Force
Install-ADDSForest -DomainName $domain -DomainNetbiosName $netbios -SafeModeAdministratorPassword $recovery `
    -InstallDns -NoRebootOnCompletion -Force
Write-Output 'DOMAIN_RESTART_READY'
