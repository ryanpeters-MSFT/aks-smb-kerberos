# AKS FIPS + private Azure Files SMB over Kerberos

This POC mounts a private Azure Files SMB share on an Ubuntu 22.04 FIPS-enabled AKS node without a storage account key. The Pod reads and writes files under `/mnt/azure`; the Azure Files CSI driver handles authentication and mounting on the node.

## What makes Kerberos work

1. **Storage account:** Create an SMB share and enable [Managed Identity for SMB](https://learn.microsoft.com/azure/storage/files/files-managed-identities) with `--enable-smb-oauth true`. The [SMB security profile](https://learn.microsoft.com/azure/storage/files/files-smb-protocol#smb-security-settings) must also allow Kerberos. These are separate settings: SMB OAuth does not enable Kerberos in the profile. No AD domain join is needed for this managed-identity flow.
2. **Identity and permissions:** Grant the AKS **kubelet managed identity** `Storage File Data SMB MI Admin` on the storage account. The CSI node driver uses the node's Azure Instance Metadata Service (IMDS) to get a Microsoft Entra access token for that identity and uses SMB OAuth to obtain the Kerberos ticket. Azure role assignments must propagate before the mount can succeed.
3. **CSI mount:** Use a Linux node and an [Azure Files CSI driver that supports managed-identity mounts](https://github.com/kubernetes-sigs/azurefile-csi-driver/blob/master/docs/managed-identity-mount.md#static-provisioning). The [static PV](./k8s/pv.yaml) uses `file.csi.azure.com` with `mountWithManagedIdentity: "true"`. Omitting `clientID` selects the kubelet identity. The [Pod](./k8s/pod.yaml) references the [PVC](./k8s/pvc.yaml); it doesn't need a storage key, service-account token, or Azure SDK.

The default SMB security profile already allows Kerberos. This demo applies [smb-security.json](./smb-security.json) to go further: it **excludes NTLMv2** so the SMB service rejects storage-account-key mounts, and restricts SMB to version 3.1.1, AES-256 Kerberos tickets, and AES-GCM channel encryption. The script also disables Shared Key authorization on the account. These restrictions enforce the demo's policy; they aren't all prerequisites for a managed-identity mount.

**Optional networking best practice:** A [private endpoint](https://learn.microsoft.com/azure/storage/files/storage-files-networking-overview) is recommended to limit network exposure, but it isn't a Kerberos requirement. The AKS node must resolve the storage account's normal file hostname (`<account>.file.core.windows.net` in Azure public cloud) and reach it on TCP 445, whether using the public or private endpoint. This demo disables public network access and uses private DNS to resolve that hostname to the private endpoint IP.

## How this differs from a key-based mount

With a conventional key-based Azure Files SMB mount, the CSI driver uses a storage account key (often from a Kubernetes Secret) to authenticate over NTLMv2. NTLMv2 relies on MD5, which the FIPS-enabled Linux node blocks. In this POC, the CSI driver uses **Kerberos (`sec=krb5`)** instead. From the application's perspective, nothing changes: it reads and writes through the mounted filesystem.

The POC uses the **kubelet managed identity**, not **Microsoft Entra Workload ID** or the AKS control-plane identity. The kubelet identity is already attached to the nodes, so the demo does not need OIDC federation or a dedicated Pod service account. It is a shared node identity with a privileged storage role, not per-Pod storage isolation. The operator's Entra sign-in for `kubectl` is separate from storage mount authentication.

## Other identities for the SMB mount

| Option | What changes |
| --- | --- |
| [Microsoft Entra Workload ID](https://learn.microsoft.com/azure/aks/create-volume-azure-files) | On Linux AKS 1.35.0 or later, enable OIDC and Workload ID, then federate the Pod's Kubernetes service account with a user-assigned managed identity. In the PV, use `mountWithWorkloadIdentityToken: "true"` instead of `mountWithManagedIdentity`, and set `clientID` to that identity's client ID. This ties the mount identity to the workload's service account. |
| [Separate node-managed identity](https://github.com/kubernetes-sigs/azurefile-csi-driver/blob/master/docs/managed-identity-mount.md) | Attach a different user-assigned managed identity to the node pool's VM scale set. Keep `mountWithManagedIdentity: "true"` and set `clientID` to that identity's client ID. The driver still uses IMDS, so access is node-level, but the storage role is no longer tied to the kubelet identity. |

Both options require `Storage File Data SMB MI Admin` on the storage account for the selected identity. The CSI driver still uses Kerberos, and the application still reads and writes through `/mnt/azure` without a storage account key.

The driver supports [one SMB mount identity per node per storage account](https://github.com/kubernetes-sigs/azurefile-csi-driver/blob/master/docs/managed-identity-mount.md#limitations), even with Workload ID. If workloads need different identities for the same account, keep them on separate nodes or use separate storage accounts.

## Provision resources

Sign in with an Azure CLI user that can provision resources, fetch AKS user credentials, and assign Azure roles on the new resources (for example, Owner in a demo subscription). Run these commands from the project root:

```powershell
# run setup with default parameters
.\setup.ps1
```

By default, [setup.ps1](./setup.ps1) creates `akssmbkerberos` in `rg-aks-smb-kerberos` in `centralus`, using the regional AKS default version. For a fresh deployment, pass `-suffix` if `stakssmbkrbq7m4` is taken. The script merges the cluster into your usual kubeconfig and deploys the Pod and PVC in namespace `smb`.

## Validate the deployment

Setup provisions the Azure and Kubernetes resources but does not run the smoke test. To validate the deployment, select the `akssmbkerberos` Kubernetes context and run [test.ps1](./test.ps1) from the project root:

```powershell
.\test.ps1
```

The test shows the Pod and PVC status, FIPS kernel flag, and CIFS mount options. It checks that the mount uses Kerberos (`sec=krb5`), regardless of whether it uses a public or private endpoint. It then writes a marker to `/mnt/azure/poc.txt` and verifies that a replacement Pod can read it back. The PVC, PV, and share stay in place. A failed check exits with code `1`.

The demo was tested in `centralus` on AKS `1.36.6` with SMB 3.1.1 over the storage private endpoint.