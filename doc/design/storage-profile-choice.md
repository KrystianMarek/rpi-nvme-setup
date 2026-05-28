# Choosing a STORAGE_PROFILE

The image builds a single `rpi5-nvme-base` artefact, but the `.env`
variable `STORAGE_PROFILE` selects how the second firstboot phase
(`rpi-storage-provision.service`) treats the remaining `rpi_vg` free
space. This note explains which profile fits which cluster shape so the
default `none` (in `.env.example`) is an informed opt-in rather than a
silent skip.

## The cluster shape this project targets

A mixed-architecture Kubernetes cluster:

- **Masters / control plane**: Raspberry Pi 5 (8 GiB) + 52Pi EP-0241 +
  NVMe SSD. Hosts the API server, controller-manager, scheduler, etcd
  and a few system pods (CoreDNS, kube-proxy, CNI agents, metrics).
  Steady-state RAM ~1.5-3 GiB.
- **Workers**: amd64 nodes (mini-PC, server, or VM). Hosts real
  workloads and any storage replicas.

This is the topology the defaults are tuned for. A homelab where the
Pi is also a worker still works, but you will want to bump
`ROOT_LV_SIZE` and review the per-profile trade-offs below.

## Profile matrix

| Profile     | Containerd LV                 | k8s_storage LV                          | Best for                                       | Avoid when                                    |
| ----------- | ----------------------------- | --------------------------------------- | ---------------------------------------------- | ---------------------------------------------- |
| `none`      | not created                   | not created                             | first build / inspection / customising         | you want PVs on day one                        |
| `localpath` | ext4 -> `/var/lib/containerd` | ext4 -> `/opt/local-path-provisioner`   | single-node clusters, dev / CI, cache-only PVs | you need replicated PVs across nodes           |
| `longhorn`  | ext4 -> `/var/lib/containerd` | ext4 -> `/var/lib/longhorn`             | mixed-arch clusters that need replicated block | you also need CephFS / S3 object storage      |
| `rook`      | ext4 -> `/var/lib/containerd` | raw (no mkfs, Rook discovers it)        | clusters with amd64 OSD workers + CephFS / S3  | only RPi-class hardware is available for OSDs |

## Why Longhorn is the default recommendation for this topology

Source: [oneuptime - Kubernetes Storage Layers (Nov 2025)][oneuptime],
[picluster.ricsanfre.com - Longhorn on Pi K8s][picluster],
[Rook design - resource constraints][rook-design], [K3s
requirements][k3s-req].

- **Multi-arch support**: Longhorn ships arm64 + amd64 images. Replicas
  on amd64 workers and an iSCSI client on the arm64 Pi master
  interoperate cleanly.
- **Per-node footprint**: ~1 GiB RAM per replica engine pod. Manager /
  CSI / instance-manager are lightweight enough to colocate on the Pi
  master without competing with etcd for cache.
- **Day-2 ergonomics**: Web UI, snapshots, recurring backups to S3 /
  NFS, replica rebuild without manual CRUSH manipulation. The "it just
  runs" experience matches the maintenance budget a homelab / edge
  cluster can sustain.
- **Failure mode**: replication at the volume layer; high-write
  workloads can saturate the cluster network faster than Ceph erasure
  coding, but RPi-master clusters rarely push that throughput.

The recommended Longhorn topology for this project: **pin all replicas
to amd64 worker nodes**. The RPi master ships the iSCSI prerequisites
(`open-iscsi`, `iscsid` enabled, `iscsi_tcp` + `dm_crypt` modules
persisted) so it can mount Longhorn volumes for system pods (cert
storage, monitoring), but it should not host replica disks. Use
`node.longhorn.io/create-default-disk=false` on Pi nodes and a
`Selector` on the `defaultDataPath` storage class.

## When to pick `rook` instead

Rook is the right choice when:

- The cluster also needs **CephFS** (RWX filesystem) or **RGW** (S3
  object), not just block volumes.
- There are **>=3 amd64 worker nodes**, each with >=16 GiB RAM and a
  dedicated NVMe / SSD for OSDs (Ceph wants ~4 GiB RAM per OSD plus
  CPU bursts during scrub / recovery).
- The team can budget a week for failure-drill exercises (OSD down,
  disk replacement, node loss, MON recovery) before going to
  production.

Even with Rook selected, **do not run OSDs on RPi masters**: the RAM
and CPU cost of co-locating an OSD with etcd is prohibitive, and the
iSCSI / scrub I/O competes with control-plane fsyncs. The `rook`
profile here leaves the Pi's `k8s_storage` LV raw and emits
`/etc/rook-disk-hint`; you can advertise that LV to Rook if you really
want Pi-hosted OSDs, but the recommended layout uses worker disks for
OSDs and leaves the Pi LV un-claimed.

## When to pick `localpath` instead

local-path-provisioner is the simplest CSI: it carves a directory on a
single node and hands it out as a PV. Pick it when:

- The cluster is **single-node** or a dev / CI sandbox.
- PVs do not need replication: scratch space, build caches, downloaded
  images, dev databases.
- You want zero day-2 ops cost.

`localpath` is also a sensible starting point for a fresh cluster:
deploy it, prove the cluster works end-to-end, then migrate to
Longhorn (or Rook) without redoing the node layout - the dedicated
`k8s_storage` LV is already in place and ext4-mounted.

## Sizing the LVs

Defaults (override per node in `/etc/rpi-storage-provision/config.env`
or globally pre-build in `.env`):

| Variable              | Default     | Reasoning                                                            |
| --------------------- | ----------- | -------------------------------------------------------------------- |
| `ROOT_LV_SIZE`        | `50G`       | Debian + kubelet + etcd + system charts fit in <10 GiB; rest is room |
| `CONTAINERD_LV_SIZE`  | `100G`      | image cache for cluster system images + user workloads               |
| `K8S_LV_SIZE`         | `100%FREE`  | the rest; on a 1 TB NVMe that is ~850 GiB                            |

On a 1 TB NVMe a typical layout becomes:

```
nvme0n1p1       512 MiB   /boot/firmware (BOOTFW)
nvme0n1p2       953 GiB   LVM PV / VG rpi_vg
  root           50 GiB   /
  containerd    100 GiB   /var/lib/containerd
  k8s_storage  ~803 GiB   profile-specific
```

If you intend to also run heavy workloads on the Pi (worker role,
operators with large image footprints, etc.), bump `ROOT_LV_SIZE` to
100 GiB and reduce `K8S_LV_SIZE` accordingly.

## Idempotency note

Switching profile after the first run does not reformat existing LVs.
The unit gates on `/var/lib/rpi-storage-provision.done`. To re-run
after switching profile:

```bash
sudo umount /var/lib/containerd /opt/local-path-provisioner /var/lib/longhorn 2>/dev/null
sudo lvremove -fy rpi_vg/containerd rpi_vg/k8s_storage
sudo sed -i '/# rpi-storage-provision$/d' /etc/fstab
sudo rm -f /var/lib/rpi-storage-provision.done /etc/local-path-hint /etc/rook-disk-hint
sudo rm -f /etc/modules-load.d/longhorn.conf /etc/modules-load.d/rook.conf
sudo $EDITOR /etc/rpi-storage-provision/config.env   # set STORAGE_PROFILE
sudo systemctl start rpi-storage-provision.service
```

## References

- [oneuptime][oneuptime] - Kubernetes Storage Layers: Ceph vs Longhorn
  vs Everything Else (Nov 2025).
- [picluster.ricsanfre.com][picluster] - Distributed Block Storage
  (Longhorn) on Pi Kubernetes Cluster.
- [Rook design - resource constraints][rook-design] - Rook OSD / MON
  CPU / RAM expectations.
- [K3s requirements][k3s-req] - Control plane sizing and disk
  requirements.

[oneuptime]: https://oneuptime.com/blog/post/2025-11-27-choosing-kubernetes-storage-layers/
[picluster]: https://picluster.ricsanfre.com/docs/longhorn/
[rook-design]: https://github.com/rook/rook/blob/master/design/ceph/resource-constraints.md
[k3s-req]: https://docs.k3s.io/installation/requirements
