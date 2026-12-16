# Windows AKS FIPS + Azure Files SMB Kerberos

This lab is separate from the Linux demo: its own resource group, AKS cluster, network, AD DS domain, Key Vault, and storage account. It uses a Linux system node and a Windows Server 2025 FIPS workload node. The Windows application connects directly to the Azure Files UNC path; there is no PV, PVC, or Azure Files CSI mount.

## How the application gets access

1. The Windows Pod runs as `NT AUTHORITY\NETWORK SERVICE` with an [AKS gMSA credential spec](https://learn.microsoft.com/azure/aks/use-group-managed-service-accounts). The kubelet identity reads the bootstrap domain credential from Key Vault so the Windows credential provider can retrieve the gMSA password. The secret uses the fully qualified AD domain (`smbdemo.test`), not the NetBIOS name. The kubelet identity is **not** the SMB identity.
2. The application opens `\\<account>.file.core.windows.net\smb-demo\app` as its data directory. Windows uses the gMSA to obtain a `cifs/<account>.file.core.windows.net` ticket from the AD domain controller and uses that ticket to authenticate to Azure Files. This is [Azure Files AD DS authentication](https://learn.microsoft.com/azure/storage/files/storage-files-identity-ad-ds-enable), not SMB OAuth.
3. Azure Files applies the lab account's [default share permission](https://learn.microsoft.com/azure/storage/files/storage-files-identity-assign-share-level-permissions) for authenticated identities and the Windows ACL on `app`. The default share role is account-wide; the directory ACL grants the demo gMSA modify access. The storage account rejects NTLMv2 and allows SMB only through the private endpoint.

Point an application that supports UNC paths at the value of `APP_DATA_PATH` in the [Pod manifest](./k8s/pod.yaml). It can use its usual file APIs, such as `File.WriteAllText` and `File.ReadAllText`, without a storage SDK or key. An app that requires a local Kubernetes-mounted folder needs a different design.

## Deploy and validate

Use PowerShell 7.4+, Azure CLI, `kubectl`, and `kubelogin`. Sign in to an Azure public-cloud subscription with permission to create resources and role assignments. Run from this directory. Deployment can take time and bills for the domain-controller VM, the two AKS nodes, and networking and storage resources.

```powershell
.\setup.ps1
.\test.ps1
```

By default this uses `centralus`, resource group `rg-aks-smb-kerberos-win`, and cluster `akssmbkerberoswin`. Pass `-suffix` to setup if the globally named storage account or vault name is taken. Setup is for a fresh lab; don't rerun domain promotion on an existing VM. The test shows the Windows FIPS pool, writes and reads a unique file, checks the gMSA's CIFS ticket in the Windows ticket cache, and removes the sample file.

The lab uses a single private domain controller and is not a production reference architecture. To remove **only** the Windows lab:

```powershell
az group delete -n rg-aks-smb-kerberos-win --yes
```
