# Roadmap: post-base-image work - 2026-05-28

Captures the threads available to pick up after the base image + storage
provisioning layer + public-release polish are shipped (commits
`9d53819` -> `34c7b61`). The bd tracker is empty at the time of this
note; this doc plays the role of a long-form backlog so future sessions
have shared context before opening new bd epics.

## Status snapshot (2026-05-28)

Shipped and validated end-to-end on hardware:

- rpi-image-gen pipeline + EP-0241 firmware layer + headless identity.
- `rpi-nvme-firstboot.service` migrator: SD -> NVMe rsync, LVM
  (50 GiB root LV), boot rewire, EEPROM apply.
- `rpi-storage-provision.service`: 100 GiB containerd LV + k8s_storage
  LV, profile dispatch (none / localpath / longhorn / rook), idempotent.
- Dry-run + shellcheck CI hooks; storage-dry-run smoke test covers all
  four profiles.
- IPs and personal identifiers scrubbed; README, runbook, plans,
  reference snapshot, and new storage-profile-choice design doc all
  refreshed for public release.

What is *not* in the image yet falls into four threads, presented in
priority order.

## Thread 1 - iPXE / network boot delivery (P1)

Original project goal: "the same payload is structured so the rootfs
can later be served via iPXE / network boot without changes". The
EEPROM already sets `NET_INSTALL_AT_POWER_ON=1` and there is an empty
`ipxe/` placeholder, but nothing actually serves the payload.

Concrete deliverables:

- A reference TFTP / HTTP layout (probably under `ipxe/server/`) that
  serves:
  - `bootcode.bin`, `start4.elf`, `fixup4.dat` etc. for the Pi 5
    bootloader's network stage.
  - An iPXE script that chainloads the same rootfs image we already
    build (or an unpacked rootfs tarball + kernel + initrd).
  - A small `dnsmasq` example config showing the DHCP options that
    point Pi clients at the iPXE script.
- A documented diskless re-provisioning flow: power on a Pi with no SD
  and no NVMe, watch it pull the rootfs over the network, run both
  firstboot phases against a freshly-attached NVMe.
- A test that proves the iPXE-delivered payload boots the same
  firstboot.service as the SD path (re-use the existing dry-run / live
  validation harness).

Open questions:

- Do we ship a containerised reference server (`docker-compose` with
  tftpd-hpa + lighttpd + dnsmasq) or just config snippets?
- Do we support pure HTTP boot (Pi 5 firmware supports it on recent
  releases) or only TFTP -> iPXE -> HTTP chain?

## Thread 2 - Multi-node identity injection (P2)

`.env` currently bakes a single `HOSTNAME` per image. For a cluster
this means either rebuilding per node (slow) or hand-editing the SD
post-flash (error-prone).

Concrete deliverables:

- A new layer `images/layer/per-node-identity` that reads
  `/boot/firmware/node.env` at first boot (FAT partition is the only
  thing accessible from another OS without mounting ext4 16K-block).
  Variables consumed: `NODE_HOSTNAME`, `NODE_ROLE`,
  `NODE_STORAGE_PROFILE`, `NODE_SSH_KEY_OVERRIDE`.
- A `scripts/mint-sd.sh device < node.yaml` helper that flashes a
  golden image and writes `node.env` into the FAT partition in one
  shot.
- Service ordering: `per-node-identity.service` must run *before*
  `rpi-nvme-firstboot.service` (which currently consumes
  `HOSTNAME` baked at build time) so a single image serves the whole
  fleet.

Open questions:

- Do we keep the existing `.env`-baked HOSTNAME as a fallback default
  or remove it once node.env exists?
- Should `node.env` also set `K8S_TOKEN` / cluster join material, or
  leave that to a separate cluster-bootstrap layer?

## Thread 3 - CI for public release (P2)

Currently lint runs only via `pre-commit` on the developer's machine.
For a public repository the contract should be enforced upstream.

Concrete deliverables:

- `.github/workflows/ci.yml` (or `.gitea/workflows/ci.yml` depending
  on where the public repo lands) running on every PR:
  - `pre-commit run --all-files` (markdownlint + shellcheck + standard
    hygiene).
  - `scripts/test/storage-dry-run.sh` (all four profiles).
  - `scripts/test/firstboot-dry-run.sh`.
  - Optional: `bash -n` syntax check on every layer's
    `customize-hooks:` block extracted from YAML.
- A nightly job (or release tag job) that runs the full
  `scripts/build.sh` in BUILD_MODE=container to catch upstream
  rpi-image-gen / Debian Trixie regressions.
- A `CONTRIBUTING.md` pointing at AGENTS.md + the CI contract.

## Thread 4 - Operator helper scripts + self-check (P3)

Quality-of-life that we know we want from the live-testing iteration
but never promoted.

Concrete deliverables:

- `scripts/teardown-storage.sh` - the umount / lvremove / sed-fstab /
  rm-markers helper used during live iteration. Referenced from the
  storage profile guide already; today it lives only in chat history.
- `scripts/teardown-nvme.sh` - wipefs / sgdisk-zap helper for full
  NVMe re-provisioning. Same story.
- `scripts/post-boot-check.sh` (or a unit:
  `rpi-postboot-check.service`) that runs after both firstboot phases
  finish and asserts the expected end state (`lvs` lists root +
  containerd + k8s_storage, mounts present, EEPROM vars match,
  cmdline.txt root= points at the LV). On failure it writes
  `/var/lib/rpi-postboot-check.failed` + a journal record - useful for
  cluster bootstrap automation that needs to know when a node is
  ready.

## Thread 5 - k3s / cluster bootstrap (deferred)

Explicitly out of scope in the original plan. Worth listing here so it
does not surprise a future reader.

If picked up: a new layer `images/layer/k3s-bootstrap` that:

- Installs k3s server / agent depending on `NODE_ROLE` (depends on
  Thread 2).
- Wires k3s to the dedicated containerd LV (`--container-runtime-endpoint`
  pointing at the LV-backed containerd or k3s-embedded one).
- Joins or initialises the cluster based on `K8S_TOKEN` material.

If we go here, split it across at least three bd epics (install,
networking / CNI prereqs, cluster join workflow).

## Dependency graph

```
Thread 1 (iPXE)             - independent
Thread 2 (node-identity)    - independent
Thread 3 (CI)               - independent, low risk
Thread 4 (helpers / check)  - independent, low risk
Thread 5 (k3s)              - depends on Thread 2 (per-node config)
```

No threads block each other except Thread 5 -> Thread 2. CI (Thread 3)
is the cheapest win and unblocks public PR review.
