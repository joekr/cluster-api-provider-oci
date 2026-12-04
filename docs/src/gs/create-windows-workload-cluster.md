

# Create a Windows workload cluster

## Overview

CAPOCI runs the [Kubernetes control plane][kubernetes-control-plane] on Linux in Oracle Cloud Infrastructure (OCI). To add Windows workers, build a Windows image and generate the `windows-calico` flavor from the [CAPOCI release][capoci-latest-release]. Then install [Calico and the OCI Cloud Controller Manager](#install-calico-cni-provider-and-oci-cloud-controller-manager).

## Known Limitations

The Windows workload cluster has known limitations:

- Use a Windows image prepared for the worker shape and Kubernetes version. The bootstrap gate requires Windows PowerShell 5.1 and containerd 2.1 or later. Configure the CRI CNI `bin_dirs` array on one line with at least the directory where Calico installs its CNI binary.
- CNI provider support is [Calico in VXLAN mode][calico-windows]
- [Block volumes][block-volume] are not currently supported
- Bring Your Own License (BYOL) is not supported
- See [Calico windows docs][calico-limitations] for their limitations 

## Licensing

BYOL is currently not supported using CAPOCI. For more info on Windows Licensing
see the [Compute FAQ documentation][compute-windows-faq].

## Build a Windows image

Build a custom Windows worker image from an OCI platform image. For a Windows Server 2022 VM, use an Image Builder version with OCI VM support and follow the [OCI Image Builder guide][image-builder].

Include kubeadm, kubelet, and containerd. Use Cloudbase-Init 1.1.9 or later with the OCI Instance Metadata Service v2 (IMDSv2). Verify the installed Cloudbase-Init version and metadata service.

The OCI Windows Server 2022 recipe starts containerd automatically. Cloudbase-Init runs user data before it sets the hostname. If Cloudbase-Init changes the hostname, it can restart Windows during provisioning.

Check that the Windows platform image and worker shape are available in the region and availability domain where you deploy.

## Create a new Windows workload cluster

It is recommended to have the following guides handy:

- [Windows Cluster Debugging][windows-cluster-debug]
- [Windows Container Debugging][windows-containers-debug]

When using `clusterctl` to generate the cluster use the `windows-calico` example flavor. 

The following example uses a Windows VM worker. The template leaves the physical NIC index unset for the secondary VNIC.

```bash
OCI_COMPARTMENT_ID=<compartment-id> \
OCI_CONTROL_PLANE_IMAGE_ID=<linux-custom-image-id> \
OCI_NODE_IMAGE_ID=<windows-custom-image-id> \
OCI_SSH_KEY=<ssh-key>  \
NODE_MACHINE_COUNT=1 \
OCI_NODE_MACHINE_TYPE=VM.Standard.E4.Flex \
OCI_NODE_MACHINE_TYPE_OCPUS=2 \
OCI_CONTROL_PLANE_MACHINE_TYPE_OCPUS=3 \
OCI_CONTROL_PLANE_MACHINE_TYPE=VM.Standard3.Flex \
CONTROL_PLANE_MACHINE_COUNT=3 \
KUBERNETES_VERSION=<k8s-version> \
clusterctl generate cluster <cluster-name> \
--target-namespace default \
--flavor windows-calico | kubectl apply -f -
```

### Access workload cluster Kubeconfig

Execute the following command to list all the workload clusters present:

```bash
kubectl get clusters -A
```

Execute the following command to access the kubeconfig of a workload cluster:

```bash
clusterctl get kubeconfig <cluster-name> -n default > <cluster-name>.kubeconfig
```

### Install Calico CNI Provider and OCI Cloud Controller Manager

#### Install Calico

Follow the [Calico for Windows operator installation][calico-windows] for your Kubernetes version. Configure an HNS Windows dataplane, VXLAN encapsulation, and strict IPAM affinity.

During bootstrap, CAPOCI finds the secondary VNIC through IMDSv2, matches its MAC to the Windows adapter, and configures it as `Ethernet 2`. Set `spec.windowsNodes.vxlanAdapter` to `Ethernet 2` in the Tigera Operator `Installation`.

Configure Calico address autodetection so the Windows node advertises the secondary VNIC IP as its tunnel endpoint. To use a dedicated tunnel subnet, set `vnicAttachments[].subnetName` on the Windows machine template to the name from the `OCICluster` network spec and include that subnet in the Calico address autodetection settings.

Set `WINDOWS_CALICO_VXLAN_PEER_CIDRS` when generating the template if your peers use different subnets. It defaults to the flavor's control-plane and worker subnets, `10.0.0.0/29,10.0.64.0/20`. Bootstrap allows inbound VXLAN on UDP 4789 from those peer subnets and the secondary VNIC subnet. For off-subnet peers, Windows routes traffic to the listed prefixes through the secondary VNIC's OCI gateway. Add matching OCI network security group rules for custom peer subnets.

Allow TCP port 5473 from the node subnets to nodes running Calico Typha. The template covers the default control-plane and worker subnets. Include any custom node subnet in the network security group rules.

Bootstrap uses the OCI instance name and ID to configure kubelet's node identity and provider ID. After reboot, the startup gate lets kubelet retry pod network setup until Calico has rebuilt its overlay and host endpoint. The gate restores the secondary VNIC routes for off-subnet peers and the node's local pod block so Windows host readiness probes can reach pods. Calico continues to manage its CNI binary in a separate directory.

#### Install OCI Cloud Controller Manager

By default, the [OCI Cloud Controller Manager (CCM)][oci-ccm] is not installed into a workload cluster. To install the OCI CCM, follow [these instructions][install-oci-ccm].

### Scheduling Windows containers

With the cluster in a ready state and CCM installed, an [example deployment][win-webserver-deployment]
can be used to test that pods are scheduled. Accessing the deployed pods and using `nslookup` you can 
[test that the cluster DNS is working][win-webserver-dns].


[block-volume]: https://docs.oracle.com/en-us/iaas/Content/GSG/Tasks/addingstorage.htm
[calico-limitations]: https://docs.tigera.io/calico/latest/getting-started/kubernetes/windows-calico/limitations
[calico-windows]: https://docs.tigera.io/calico/latest/getting-started/kubernetes/windows-calico/operator
[capoci-latest-release]: https://github.com/oracle/cluster-api-provider-oci/releases/latest
[compute-windows-faq]: https://www.oracle.com/cloud/compute/faq/#category-windows
[image-builder]: https://image-builder.sigs.k8s.io/capi/providers/oci#building-a-windows-image
[install-ccm]: ../gs/create-workload-cluster.md#install-oci-cloud-controller-manager-and-csi-in-a-self-provisioned-cluster
[install-oci-ccm]: ./install-oci-ccm.md
[install-oci-cli]: https://docs.oracle.com/en-us/iaas/Content/API/SDKDocs/cliinstall.htm
[kubernetes-control-plane]: https://kubernetes.io/docs/concepts/overview/components/#control-plane-components
[oci-ccm]: https://github.com/oracle/oci-cloud-controller-manager
[win-webserver-deployment]: https://kubernetes.io/docs/concepts/windows/user-guide/
[win-webserver-dns]: https://kubernetes.io/docs/tutorials/services/connect-applications-service/#dns
[windows-cluster-debug]: https://kubernetes.io/docs/tasks/debug/debug-cluster/windows/
[windows-containers-debug]: https://learn.microsoft.com/en-us/virtualization/windowscontainers/kubernetes/common-problems


