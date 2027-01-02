# Flatcar Container Linux Kubernetes workers (docs/agents/nodes.md, "Flatcar
# workers"; runbook docs/runbooks/flatcar-workers.md).
#
# Why: a worker's boot is bound by reads from the HDD mirror (local-lvm) that
# every guest shares. On the ssd VG the kernel starts 4.5 s after power-on,
# against 72 s from the HDD (measured 2026-12-28 on a clone of k8s-node5). So
# a worker here boots a read-only Flatcar OS from the ssd VG and keeps the
# bulk data on a second disk on local-lvm:
#
#   ssd VG (scsi0)        what a boot reads in many small pieces: OS, /etc,
#                         the kubernetes sysext, kubelet state, the runtime's
#                         per-container records
#   local-lvm (scsi1)     ext4 "kube-data" at /var/mnt/data, bind-mounted
#                         wherever the node writes (local.data_binds): image
#                         layers, container writes, pulled layers before
#                         unpack, containerd's database (read ahead whole at
#                         start), emptyDirs, /var/log, CNI state,
#                         Calico's and Alloy's paths
#
# So the SSD takes writes only when containers start and stop: the runtime's
# container records, the kubelet's state and the journal commits their
# fsyncs force, 1-40 KiB/s with container churn (docs/runbooks/flatcar-workers.md,
# "SSD writes"). FlatcarWorkerSSDWrites alerts when a new writer lands there.
#
# The snapshotter ROOT is on the HDD, not only its snapshots/ directory: the
# kubelet sizes imagefs from the filesystem that holds the snapshotter root,
# so a split there would compare 180 GiB of layers with the ssd disk's 30 GB.
# The ssd VG is one unmirrored disk; a worker is rebuilt from this stack when
# it fails, and nothing on it is the only copy of anything.
#
# Lifecycle: Ignition runs once, at a VM's first boot. A change to the Butane
# config below reaches a worker only when the worker is rebuilt: drain it,
# delete its Node, bump its `generation`, apply (runbook, "When to rebuild").
# Neither upgrade needs one. Flatcar updates its OS itself (update-engine,
# A/B /usr partitions) and kured reboots the node once /run/reboot-required
# appears. The k8s-version-upgrade chain moves the kubelet in place: it swaps
# the kubernetes system extension and reboots the node
# (scripts/update_k8s_flatcar.sh).
#
# The token (Vault secret/k8s-flatcar-workers pve_api_token, user
# terraform-workers@pve) has the TFWorkers role on the pool
# k8s-flatcar-workers, which every worker joins at creation, and on the
# storages, node and SDN zone this stack uses, nothing else
# (playbooks/pve-host.yml, tag workers-tf).

# required_providers (vault, proxmoxbpg, kubernetes, ct, random) are generated
# by this stack's terragrunt.hcl.

ephemeral "vault_kv_secret_v2" "stack" {
  mount = "secret"
  name  = "k8s-flatcar-workers"
}

provider "proxmoxbpg" {
  endpoint  = "https://192.168.1.127:8006/"
  api_token = ephemeral.vault_kv_secret_v2.stack.data["pve_api_token"]
  # PVE's self-signed certificate, as in stacks/opnsense.
  insecure = true

  # Snippets (the Ignition configs) can only be written over SSH: PVE's upload
  # API takes iso, vztmpl and import content only. The key is this stack's own
  # (authorized on the host by playbooks/pve-host.yml, from 10.0.20.0/24 and
  # the devvm only).
  ssh {
    agent       = false
    username    = "root"
    private_key = ephemeral.vault_kv_secret_v2.stack.data["ssh_private_key"]
    node {
      name    = "pve"
      address = "192.168.1.127"
    }
  }
}

# Viktor's SSH public key alone: a whole-path read would save every
# personal secret under secret/viktor in this state.
# The k8s-version-upgrade chain logs in as wizard with its own key.
module "k8s_upgrade_ssh_public_key" {
  source = "../../modules/vault/kv_field"
  path   = "k8s-upgrade"
  field  = "ssh_key_pub"
}

# A worker built now joins at the cluster's version, read here rather than
# pinned, so a rebuild after an upgrade needs no edit.
data "kubernetes_config_map_v1" "kubeadm_config" {
  metadata {
    name      = "kubeadm-config"
    namespace = "kube-system"
  }
}

# The Flatcar sysext bakery's checksums for the kubernetes extension, the
# list the upgrade chain checks too. Unsigned; fetched over HTTPS from the
# bakery's GitHub releases.
data "http" "kubernetes_sysext_sums" {
  url = "https://extensions.flatcar.org/extensions/kubernetes/SHA256SUMS"

  lifecycle {
    postcondition {
      condition     = self.status_code == 200
      error_message = "Could not read the kubernetes sysext checksums (HTTP ${self.status_code})."
    }
  }
}

module "viktor_ssh_public_key" {
  source = "../../modules/vault/kv_field"
  path   = "viktor"
  field  = "ssh_public_key"
}

# The cluster CA, for the join's discovery kubeconfig.
data "kubernetes_config_map_v1" "kube_root_ca" {
  metadata {
    name      = "kube-root-ca.crt"
    namespace = "kube-system"
  }
}

locals {
  # The Flatcar release a new build starts from. A worker may name another
  # one in `flatcar_version` (k8s-node1 does, for its NVIDIA driver).
  flatcar_version = "4757.2.6"
  # Each release a worker is built from: its channel and the SHA512 of
  # flatcar_production_proxmoxve_image.img from the release's .DIGESTS.asc,
  # whose clear signature was verified against the Flatcar image signing key
  # F88C FEDE FF29 A5B4 D952 3864 E25D 9AED 0593 B34A (4757.2.6 on
  # 2026-12-28, 4890.1.0 on 2027-01-02).
  flatcar_images = {
    "4757.2.6" = { channel = "stable", sha512 = "6d39e0b1a075f5c28e98e8bb6aafe2d1ca46a14e8f947676548ee29b0292de5dd8db7314da66821544fb79c4f3dd79628d92d373570bd56ec9cb696b3afc8c36" }
    "4890.1.0" = { channel = "beta", sha512 = "3d8095738634a1fae4b74d38fc93b54615bf24cfa615f1233d674d79237606543af5a891c2494513fd3353ccc2f7a5f120b7cf0d1c958e110886ea57bfceda71" }
  }
  worker_flatcar = { for name, w in local.workers : name => lookup(w, "flatcar_version", local.flatcar_version) }

  # The kubelet, kubeadm and kubectl come from the Flatcar sysext bakery's
  # kubernetes extension, at the cluster's version. No systemd-sysupdate: it
  # would take each patch as it appears, before the control plane has it, and
  # a kubelet must never be newer than the API server.
  kubernetes_version = yamldecode(data.kubernetes_config_map_v1.kubeadm_config.data["ClusterConfiguration"]).kubernetesVersion
  kubernetes_sysext  = "kubernetes-${local.kubernetes_version}-x86-64.raw"
  kubernetes_sysext_sha256 = one(compact([
    for line in split("\n", data.http.kubernetes_sysext_sums.response_body) :
    split("  ", line)[0] if length(split("  ", line)) == 2 && endswith(line, "  ${local.kubernetes_sysext}")
  ]))

  # A worker's Ignition with what changes without a rebuild taken out: its
  # bootstrap token (new each generation) and the kubernetes sysext (the
  # upgrade chain swaps it in place). Each VM keeps the fingerprint it was
  # built from in its description; output rebuild_pending lists the workers
  # whose fingerprint differs, so Butane changes from several sessions add up
  # to one rebuild per worker (runbook, "Rebuild pending workers").
  ignition_fingerprint = { for name, w in local.workers : name => substr(nonsensitive(sha256(replace(replace(replace(
    yamlencode(local.butane[name]),
    "${random_string.token_id[name].result}.${random_password.token_secret[name].result}", "BOOTSTRAP-TOKEN"),
    coalesce(local.kubernetes_sysext_sha256, "no-sysext-sum"), "SYSEXT-SHA256"),
  local.kubernetes_sysext, "SYSEXT"))), 0, 12) }

  api_server = "https://10.0.20.100:6443"

  # The same pull-through caches as playbooks/k8s-node-tuning.yml
  # (registry_mirrors), with the upstream second so a cache outage degrades to
  # a direct pull.
  registry_cache_host = "10.0.20.10"
  registry_mirrors = {
    "docker.io"       = { upstream = "https://registry-1.docker.io", port = 5000 }
    "ghcr.io"         = { upstream = "https://ghcr.io", port = 5010 }
    "quay.io"         = { upstream = "https://quay.io", port = 5020 }
    "registry.k8s.io" = { upstream = "https://registry.k8s.io", port = 5030 }
    "reg.kyverno.io"  = { upstream = "https://reg.kyverno.io", port = 5040 }
  }
  # Traefik's LB IP: in-cluster pulls of forgejo.viktorbarzin.me images skip
  # the hairpin through OPNsense.
  traefik_lb_ip = "10.0.20.203"

  # One entry per worker. `generation` is bumped to rebuild a worker (new VM,
  # new bootstrap token); see the runbook first. `roles` are the role labels
  # below. `runtime` is "containerd" or "crio"; a CRI-O worker reads images
  # from the shared image store on the host (runbook, "CRI-O and the shared
  # image store"); changing it is a rebuild. Each worker keeps the VMID, addresses and MAC of the Ubuntu VM it
  # replaced, so every list keyed on them still holds.
  #
  # A GPU worker also sets `flatcar_version`, `nvidia_sysext` (the Flatcar
  # NVIDIA driver extension it enables) and `hostpci` (the host's PCI device,
  # passed through by playbooks/pve-host.yml, tag worker-gpu, because only
  # root@pam may set a raw PCI device). The extension is built with each
  # Flatcar release, and update-engine fetches it with every OS update.
  workers = {
    # The GPU node: the Tesla T4. Flatcar Beta 4890.1.0 for the 580 driver,
    # NVIDIA's long-term branch: Stable 4757 ships only 570, which NVIDIA last
    # updated in 2026-01. update-engine follows the stable channel, so the node
    # takes Stable updates once Stable reaches 4890 (runbook, "The GPU node").
    "k8s-node1" = {
      vmid            = 201
      ipv4            = "10.0.20.101"
      ipv6            = "2001:470:5a7f:20::101"
      mac             = "00:50:56:B0:E0:C9"
      cores           = 16
      memory_mb       = 40960
      roles           = ["gpu"]
      runtime         = "crio"
      generation      = 4
      flatcar_version = "4890.1.0"
      nvidia_sysext   = "nvidia-drivers-580-open"
      hostpci         = "0000:06:00.0"
      # Its journal survives a reboot (the journald file below says why).
      journald_persistent = true
    }
    "k8s-node2" = {
      vmid       = 202
      ipv4       = "10.0.20.102"
      ipv6       = "2001:470:5a7f:20::102"
      mac        = "00:50:56:B0:A1:36"
      cores      = 8
      memory_mb  = 32768
      roles      = ["gateway", "ci", "image"]
      runtime    = "crio"
      generation = 3
    }
    "k8s-node3" = {
      vmid       = 203
      ipv4       = "10.0.20.103"
      ipv6       = "2001:470:5a7f:20::103"
      mac        = "00:50:56:B0:A1:37"
      cores      = 8
      memory_mb  = 32768
      roles      = ["gateway"]
      runtime    = "crio"
      generation = 3
    }
    "k8s-node4" = {
      vmid       = 204
      ipv4       = "10.0.20.104"
      ipv6       = "2001:470:5a7f:20::104"
      mac        = "BC:24:11:61:66:27"
      cores      = 8
      memory_mb  = 32768
      roles      = ["gateway", "ci", "image"]
      runtime    = "crio"
      generation = 4
    }
    "k8s-node5" = {
      vmid       = 205
      ipv4       = "10.0.20.105"
      ipv6       = "2001:470:5a7f:20::105"
      mac        = "BC:24:11:51:15:46"
      cores      = 8
      memory_mb  = 32768
      roles      = ["gateway", "ci"]
      runtime    = "crio"
      generation = 5
    }
  }

  # Role labels, set by the stacks that own each role and repeated here so a
  # rebuilt worker registers with them: `kubectl delete node` drops them, and
  # those stacks re-add them only at their next apply. Keep each role's
  # workers equal to the owning stack's list.
  role_labels = {
    # stacks/proxy gateway_nodes: the egress VPN gateways.
    gateway = "proxy.viktorbarzin.me/gateway=true"
    # stacks/woodpecker local.ci_nodes: CI steps and their ci-scratch volumes.
    ci = "woodpecker.viktorbarzin.me/ci-node=true"
    # stacks/claude-agent-service local.image_nodes.
    image = "claude-agent.viktorbarzin.me/image-node=true"
    # The GPU node. llama-swap selects it (stacks/llama-cpp); the GPU
    # Operator's own labels (nvidia.com/gpu.present) come from its discovery.
    gpu = "gpu=true"
  }

  data_mount = "/var/mnt/data"
  # HDD directory => where it is bind-mounted, and its mode. Everything the
  # node writes goes here unless a boot reads it in many small pieces; a new
  # host path that writes belongs here too. Targets hold only [a-z0-9./-]: the
  # mount unit name is then the path with "-" turned into "\x2d" and "/" into
  # "-" (systemd-escape --path); the ct_config precondition enforces it.
  # The runtime's own directories first, by runtime, then the rest.
  runtime_binds = {
    containerd = {
      # Image layers and container writes. The snapshotter ROOT, not only its
      # snapshots/: the kubelet sizes imagefs from the filesystem holding it.
      "containerd-overlayfs" = { target = "/var/lib/containerd/io.containerd.snapshotter.v1.overlayfs", mode = 448 }
      # containerd's database. It takes about 38 KB of writes per transaction
      # (bbolt rewrites each changed page's path to the root), several per
      # container start, stop and layer pulled: most of what was left on the
      # SSD. containerd reads it at start; containerd-prefetch reads it first in
      # large requests.
      "containerd-metadata" = { target = "/var/lib/containerd/io.containerd.metadata.v1.bolt", mode = 457 }
      # Pulled layers, written whole before unpack and deleted after it.
      # Not containerd's tmpmounts: containerd unmounts everything under it at
      # start, the bind included, and systemd then removes the mount point, so
      # every unpack fails (generation 4 of the pilot).
      "containerd-content" = { target = "/var/lib/containerd/io.containerd.content.v1.content", mode = 493 }
    }
    crio = {
      # Image layers, container writes and CRI-O's image and container
      # records. The images in the shared store take no room here.
      "crio-storage" = { target = "/var/lib/containers/storage", mode = 448 }
    }
  }
  common_binds = {
    "kubelet-pods" = { target = "/var/lib/kubelet/pods", mode = 488 }
    # Pod logs, Calico's own log files, login records.
    "log" = { target = "/var/log", mode = 493 }
    # Not /opt/cni/bin: it stays on the SSD. calico-node's install-cni
    # compares every binary there with its own before calico-node can start,
    # and the node takes no pods until then. A boot rewrites about 140 MB
    # there (the kubelet copies the sysext's plugins, Calico its own over
    # them).
    "cni-state" = { target = "/var/lib/cni", mode = 448 }
    "calico"    = { target = "/var/lib/calico", mode = 493 }
    "alloy"     = { target = "/var/lib/alloy", mode = 493 }
    # The default StorageClass's volumes (stacks/local-path nodePathMap) and
    # Woodpecker's CI workspaces on CI nodes (stacks/openebs-hostpath
    # base_path): a CI step clones and builds there.
    "local-path" = { target = "/opt/local-path-provisioner", mode = 493 }
    "ci-scratch" = { target = "/opt/ci-scratch", mode = 493 }
  }
  data_binds = { for name, w in local.workers : name => merge(local.runtime_binds[w.runtime], local.common_binds) }
  bind_unit = { for name, binds in local.data_binds : name => {
    for dir, b in binds : dir => "${replace(replace(trimprefix(b.target, "/"), "-", "\\x2d"), "/", "-")}.mount"
  } }

  # Images a worker needs before it takes pods, by reference prefix (tag or
  # digest). boot-images-sync keeps an SSD copy of their layers and
  # boot-images-bind mounts it over the HDD paths before containerd starts
  # (runbook, "Boot-critical images on the SSD"). Calico gates the node: it
  # keeps the network-unavailable taint until calico-node runs. A copy costs
  # SSD writes once per image version: ~1.2 GB for this list on 2026-12-29.
  boot_images = [
    "quay.io/calico/",
    "registry.k8s.io/kube-proxy:",
    "registry.k8s.io/dns/k8s-dns-node-cache:",
    "registry.k8s.io/pause:",
    "registry.k8s.io/sig-storage/nfsplugin",
    "registry.k8s.io/sig-storage/csi-node-driver-registrar",
    "registry.k8s.io/sig-storage/livenessprobe",
    "ghcr.io/sergelogvinov/proxmox-csi-node",
  ]

  # CRI-O, for runtime = "crio" workers: the Flatcar sysext bakery's build of
  # the upstream static bundle (unsigned; fetched over HTTPS and checked
  # against this hash). Its minor must equal the cluster's; the
  # k8s-version-upgrade compat gate refuses an upgrade until it does. The
  # bakery's newest 1.35 is v1.35.2, eleven patches behind upstream v1.35.13
  # on 2026-12-31.
  crio_version       = "v1.35.2"
  crio_sysext        = "crio-${local.crio_version}-x86-64.raw"
  crio_sysext_sha256 = "aee4d578a4e0c337fc6f5d7721f1eea54bd95d02c6f802da244393120f1d45af"
  cri_socket = {
    containerd = "unix:///run/containerd/containerd.sock"
    crio       = "unix:///var/run/crio/crio.sock"
  }
  # The shared image store: one containers-storage tree on the Proxmox host
  # (playbooks/pve-host.yml, tag image-store), served read-only over virtio-9p
  # to each CRI-O worker, where CRI-O lists it as an additional image store.
  image_store_mount = "/var/mnt/image-store"
  image_store_unit  = "${replace(replace(trimprefix(local.image_store_mount, "/"), "-", "\\x2d"), "/", "-")}.mount"
  # containerd's default capabilities and the two sysctls containerd 2 sets in
  # each pod, so a pod behaves the same on either runtime. CRI-O's defaults
  # lack NET_RAW, SYS_CHROOT, MKNOD, SETFCAP and AUDIT_WRITE, which ping,
  # sshd and some images' entrypoints use. CRI-O skips the net sysctls for
  # host-network pods, as containerd does.
  crio_capabilities = ["CHOWN", "DAC_OVERRIDE", "FSETID", "FOWNER", "MKNOD", "NET_RAW", "SETGID", "SETUID", "SETFCAP", "SETPCAP", "NET_BIND_SERVICE", "SYS_CHROOT", "KILL", "AUDIT_WRITE"]
  crio_sysctls      = ["net.ipv4.ip_unprivileged_port_start=0", "net.ipv4.ping_group_range=0 2147483647"]

  ssh_keys = [trimspace(module.viktor_ssh_public_key.value)]
  # wizard also takes the upgrade chain's key.
  wizard_ssh_keys = concat(local.ssh_keys, [trimspace(module.k8s_upgrade_ssh_public_key.value)])

  # Labels the kubelet sets when it registers the Node, so a rebuilt worker
  # comes back with them before Proxmox CSI's node plugin starts. The same
  # labels as stacks/proxmox-csi (node_labels), whose apply sets them only
  # once per node; keep max-volume-attachments equal to its
  # local.max_volume_attachments. Then the worker's role labels.
  node_labels = { for name, w in local.workers : name => join(",", concat([
    "topology.kubernetes.io/region=pve",
    "topology.kubernetes.io/zone=pve",
    "node.csi.proxmox.sinextra.dev/name=${name}",
    "csi.proxmox.sinextra.dev/max-volume-attachments=20",
  ], [for r in w.roles : local.role_labels[r]])) }
}

# Each Flatcar image a worker uses, as import content on `local`
# (scripts/flatcar-image-upload). A no-op when the volume already exists, so CI
# never uploads twice.
resource "terraform_data" "image" {
  for_each         = toset(values(local.worker_flatcar))
  triggers_replace = ["local:import/flatcar-${each.key}-proxmoxve.qcow2", local.flatcar_images[each.key].sha512]

  provisioner "local-exec" {
    command = "${path.module}/../../scripts/flatcar-image-upload ${each.key} ${local.flatcar_images[each.key].sha512} ${local.flatcar_images[each.key].channel}"
  }
}

moved {
  from = terraform_data.image
  to   = terraform_data.image["4757.2.6"]
}

resource "terraform_data" "generation" {
  for_each = local.workers
  input    = each.value.generation
}

# A kubeadm bootstrap token per worker build. The Secret is created once, when
# the build starts, and expires after 24 h; the TokenCleaner then deletes it.
# That is why it is a local-exec and not a kubernetes_secret_v1, which would
# plan to recreate it after every expiry. The token is a Residual secret
# (docs/agents/residual-secrets.md): the Ignition user-data must carry it.
resource "random_string" "token_id" {
  for_each = local.workers
  length   = 6
  special  = false
  upper    = false
  lifecycle {
    replace_triggered_by = [terraform_data.generation[each.key]]
  }
}

resource "random_password" "token_secret" {
  for_each = local.workers
  length   = 16
  special  = false
  upper    = false
  lifecycle {
    replace_triggered_by = [terraform_data.generation[each.key]]
  }
}

resource "terraform_data" "bootstrap_token" {
  for_each         = local.workers
  triggers_replace = [random_string.token_id[each.key].result]

  provisioner "local-exec" {
    environment = {
      KUBECONFIG   = var.kube_config_path
      TOKEN_ID     = random_string.token_id[each.key].result
      TOKEN_SECRET = random_password.token_secret[each.key].result
      EXPIRATION   = timeadd(plantimestamp(), "24h")
      WORKER       = each.key
    }
    command = <<-EOT
      set -eu
      kubectl apply -f - <<EOF
      apiVersion: v1
      kind: Secret
      metadata:
        name: bootstrap-token-$TOKEN_ID
        namespace: kube-system
        labels:
          app.kubernetes.io/managed-by: k8s-flatcar-workers
      type: bootstrap.kubernetes.io/token
      stringData:
        description: "kubeadm join of $WORKER (stacks/k8s-flatcar-workers)"
        token-id: "$TOKEN_ID"
        token-secret: "$TOKEN_SECRET"
        expiration: "$EXPIRATION"
        usage-bootstrap-authentication: "true"
        usage-bootstrap-signing: "true"
        auth-extra-groups: system:bootstrappers:kubeadm:default-node-token
      EOF
    EOT
  }
}

locals {
  # Each worker's Butane config (Flatcar variant), as an HCL object;
  # data.ct_config renders it to Ignition JSON.
  butane = { for name, w in local.workers : name => {
    variant = "flatcar"
    version = "1.0.0"

    # The Proxmox image appends flatcar.autologin, which leaves a logged-in
    # shell with passwordless sudo on the serial console. Ignition removes it
    # from /oem/grub.cfg at first boot and reboots once to apply it.
    kernel_arguments = { should_not_exist = ["flatcar.autologin"] }

    passwd = {
      users = [
        { name = "core", ssh_authorized_keys = local.ssh_keys },
        # The fleet's scripts and runbooks reach nodes as wizard@<node IP>.
        { name = "wizard", ssh_authorized_keys = local.wizard_ssh_keys, groups = ["sudo"] },
      ]
    }

    storage = {
      filesystems = [{
        device          = "/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsi1"
        format          = "ext4"
        label           = "kube-data"
        wipe_filesystem = false
        # No discard pass over the new volume: QEMU counts discards against
        # the disk's 60 MB/s write cap, so mkfs's default discard of 256 GB
        # took over 40 min and stalled udev until /usr timed out (first
        # pilot boot, 2026-12-28). A new thin volume holds no data to discard.
        # assume_storage_prezeroed: a new thin volume reads as zeros, so
        # mkfs need not zero the journal and the kernel need not zero the
        # inode tables; that was 1.8 GB of writes to the HDD at first boot.
        options = ["-E", "nodiscard,assume_storage_prezeroed=1"]
        # Ignition mounts it here only to create the directories below; the
        # running system mounts it with var-mnt-data.mount.
        path = local.data_mount
      }]

      directories = concat(
        [for dir, b in local.data_binds[name] : {
          path = "${local.data_mount}/${dir}"
          mode = b.mode
        }],
        # A CRI-O GPU worker: the GPU Operator mounts CRI-O's hooks directory
        # /usr/share/containers/oci/hooks.d into its toolkit pod, a path it
        # hardcodes for CRI-O (controllers/object_controls.go, "Update CRI-O
        # hooks path", v26.7.3 and main). /usr is read-only and lacks it, so
        # the pod cannot start. The toolkit writes nothing there in its
        # "config" mode, so this directory extension only makes it exist. It
        # lives under /var, not /etc: /etc is an overlay on Flatcar, and a layer
        # on it takes /usr to overlayfs's stacking limit, so the NVIDIA module
        # helper's own overlay on /usr/lib/modules fails ("maximum fs stacking
        # depth exceeded") and the driver does not load.
        [for d in [
          { path = "/var/lib/extensions/gpu-operator-crio-hooks/usr/share/containers/oci/hooks.d", mode = 493 },
        ] : d if w.runtime == "crio" && lookup(w, "nvidia_sysext", null) != null],
      )

      links = concat(
        [
          {
            path   = "/etc/extensions/kubernetes.raw"
            target = "/opt/extensions/kubernetes/${local.kubernetes_sysext}"
            hard   = false
          },
          # Docker is unused: the kubelet runs on containerd or CRI-O.
          { path = "/etc/extensions/docker-flatcar.raw", target = "/dev/null", hard = false, overwrite = true },
        ],
        # A CRI-O worker turns the OS's containerd off the same way.
        [for l in [
          { path = "/etc/extensions/containerd-flatcar.raw", target = "/dev/null", hard = false, overwrite = true },
          { path = "/etc/extensions/crio.raw", target = "/opt/extensions/crio/${local.crio_sysext}", hard = false, overwrite = false },
        ] : l if w.runtime == "crio"],
      )

      files = concat(
        [
          {
            path     = "/etc/hostname"
            mode     = 420
            contents = { inline = "${name}\n" }
          },
          {
            path = "/opt/extensions/kubernetes/${local.kubernetes_sysext}"
            mode = 420
            contents = {
              source       = "https://extensions.flatcar.org/extensions/${local.kubernetes_sysext}"
              verification = { hash = "sha256-${local.kubernetes_sysext_sha256}" }
            }
          },
          {
            # Matched by MAC, so the interface name does not matter. Static
            # like k8s-node4/5 (PVE ipconfig0 there); the NFS route sends the
            # host's NFS traffic over its VLAN 20 leg instead of through
            # OPNsense (playbooks/vlan20-nfs-route.yml).
            path = "/etc/systemd/network/00-vlan20.network"
            mode = 420
            contents = { inline = <<-EOT
              [Match]
              MACAddress=${lower(w.mac)}

              [Network]
              DHCP=no
              IPv6AcceptRA=no
              Address=${w.ipv4}/22
              Address=${w.ipv6}/64
              Gateway=10.0.20.1
              Gateway=2001:470:5a7f:20::1
              DNS=10.0.20.1
              DNS=94.140.14.14
              Domains=viktorbarzin.lan

              [Route]
              Destination=192.168.1.127/32
              Gateway=10.0.20.3
            EOT
            }
          },
          {
            path     = "/etc/modules-load.d/kubernetes.conf"
            mode     = 420
            contents = { inline = "br_netfilter\noverlay\n" }
          },
          {
            # The fleet's values: playbooks/k8s-node-tuning.yml (rmem/wmem for
            # Traefik's QUIC, writeback every 30 s), playbooks/k8s-node-ipv6.yml,
            # and the kubeadm prerequisites. max_map_count is Ubuntu 24.04's
            # default. dirty_writeback_centisecs: why in stacks/monitoring's
            # sysctl-inotify DaemonSet, which also sets it on running workers.
            path = "/etc/sysctl.d/90-kubernetes.conf"
            mode = 420
            contents = { inline = <<-EOT
              net.bridge.bridge-nf-call-iptables = 1
              net.bridge.bridge-nf-call-ip6tables = 1
              net.ipv4.ip_forward = 1
              net.ipv6.conf.all.disable_ipv6 = 0
              net.ipv6.conf.default.disable_ipv6 = 0
              net.ipv6.conf.all.forwarding = 1
              net.ipv6.conf.default.forwarding = 1
              net.core.rmem_max = 7500000
              net.core.wmem_max = 7500000
              vm.max_map_count = 1048576
              vm.dirty_writeback_centisecs = 3000
            EOT
            }
          },
          {
            # Room for the kubelet's graceful node shutdown (its
            # shutdownGracePeriodByPodPriority sums to 155 s).
            path     = "/etc/systemd/logind.conf.d/zz-kubelet-shutdown.conf"
            mode     = 420
            contents = { inline = "[Login]\nInhibitDelayMaxSec=480\n" }
          },
          {
            # As on the Ubuntu nodes: the journal stays in RAM; Loki keeps the
            # history.
            # journald_persistent keeps the journal on disk (the data disk,
            # through the /var/log bind) across boots, with the limits
            # playbooks/k8s-node-tuning.yml gives it: k8s-node1 ignored the
            # ACPI shutdown for 180 s on 2026-12-30, and the RAM journal lost
            # the reason. The file keeps its name on such a worker too.
            path     = "/etc/systemd/journald.conf.d/50-volatile.conf"
            mode     = 420
            contents = { inline = lookup(w, "journald_persistent", false) ? "[Journal]\nStorage=persistent\nRuntimeMaxUse=200M\nSystemMaxUse=500M\nSystemKeepFree=5G\nMaxRetentionSec=7day\nCompress=yes\n" : "[Journal]\nStorage=volatile\nRuntimeMaxUse=200M\nCompress=yes\n" }
          },
        ],
        # containerd's files.
        [for f in [
          {
            path     = "/opt/bin/containerd-prefetch"
            mode     = 493
            contents = { inline = file("${path.module}/files/containerd-prefetch") }
          },
          {
            path     = "/opt/bin/boot-images-sync"
            mode     = 493
            contents = { inline = file("${path.module}/files/boot-images-sync") }
          },
          {
            path     = "/opt/bin/boot-images-bind"
            mode     = 493
            contents = { inline = file("${path.module}/files/boot-images-bind") }
          },
          {
            path     = "/etc/boot-images.list"
            mode     = 420
            contents = { inline = "${join("\n", local.boot_images)}\n" }
          },
          {
            # A whole file: Flatcar's containerd takes no conf.d drop-ins. The
            # values match playbooks/k8s-node-tuning.yml.
            path = "/etc/containerd/config.toml"
            mode = 420
            contents = { inline = <<-EOT
              version = 3
              root = '/var/lib/containerd'
              state = '/run/containerd'
              oom_score = -999

              [grpc]
                address = '/run/containerd/containerd.sock'

              [plugins.'io.containerd.cri.v1.images']
                snapshotter = 'overlayfs'
                discard_unpacked_layers = true
                max_concurrent_downloads = 3

                [plugins.'io.containerd.cri.v1.images'.pinned_images]
                  sandbox = 'registry.k8s.io/pause:3.10.1'

                [plugins.'io.containerd.cri.v1.images'.registry]
                  config_path = '/etc/containerd/certs.d'

              [plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.runc]
                runtime_type = 'io.containerd.runc.v2'

                [plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.runc.options]
                  SystemdCgroup = true
            EOT
            }
          },
          {
            path = "/etc/containerd/certs.d/forgejo.viktorbarzin.me/hosts.toml"
            mode = 420
            contents = { inline = <<-EOT
              server = "https://forgejo.viktorbarzin.me"

              [host."https://${local.traefik_lb_ip}"]
                capabilities = ["pull", "resolve"]
                skip_verify = true
            EOT
            }
          },
        ] : f if w.runtime == "containerd"],
        # CRI-O's files. The sysext's crio.service copies its defaults from
        # /usr/share/crio/etc to /etc at each start, skipping newer files;
        # these are drop-ins beside them.
        [for f in [
          {
            path = "/opt/extensions/crio/${local.crio_sysext}"
            mode = 420
            contents = {
              source       = "https://extensions.flatcar.org/extensions/${local.crio_sysext}"
              verification = { hash = "sha256-${local.crio_sysext_sha256}" }
            }
          },
          {
            # selinux = false as containerd: CRI-O turns SELinux on whenever
            # the host has it, and Flatcar's is permissive, so it enforced
            # nothing but walked every file of an image's rootfs reading its
            # label at each container create: 5 s for langfuse-worker, 23 s
            # in a burst of ten (k8s-node5, 2026-12-31).
            path = "/etc/crio/crio.conf.d/20-cluster.conf"
            mode = 420
            contents = { inline = <<-EOT
              [crio.image]
              pause_image = "registry.k8s.io/pause:3.10.1"
              pinned_images = ["registry.k8s.io/pause:3.10.1"]

              [crio.runtime]
              selinux = false
              default_capabilities = ${jsonencode(local.crio_capabilities)}
              default_sysctls = ${jsonencode(local.crio_sysctls)}
            EOT
            }
          },
          {
            # Images and containers on the data disk; the shared store is read
            # only. CRI-O cannot remove an image that is in it.
            path = "/etc/containers/storage.conf"
            mode = 420
            contents = { inline = <<-EOT
              [storage]
              driver = "overlay"
              graphroot = "${local.runtime_binds.crio["crio-storage"].target}"
              runroot = "/run/containers/storage"

              [storage.options]
              additionalimagestores = ["${local.image_store_mount}"]

              [storage.options.overlay]
              mountopt = "nodev"
            EOT
            }
          },
          {
            # The pull-through caches, as containerd's hosts.toml files below.
            # A mirror that fails falls back to the registry itself. No
            # Forgejo shortcut as containerd has: containers/image sends the
            # mirror's address as the Host header, and Traefik answers 404
            # for a bare IP, so each Forgejo pull failed there first.
            path = "/etc/containers/registries.conf.d/50-mirrors.conf"
            mode = 420
            contents = { inline = join("\n", [for registry, m in local.registry_mirrors : <<-EOT
              [[registry]]
              prefix = "${registry}"
              location = "${registry}"

              [[registry.mirror]]
              location = "${local.registry_cache_host}:${m.port}"
              insecure = true
            EOT
            ]) }
          },
        ] : f if w.runtime == "crio"],
        # A GPU worker: the Flatcar NVIDIA driver extension for its release.
        # The first boot's initrd downloads it, update-engine fetches the
        # matching one with each OS update, and nvidia.service loads the
        # modules and makes the device nodes.
        [for f in [
          {
            path     = "/etc/flatcar/enabled-sysext.conf"
            mode     = 420
            contents = { inline = "${lookup(w, "nvidia_sysext", "")}\n" }
          },
        ] : f if lookup(w, "nvidia_sysext", null) != null],
        # The directory extension above: systemd-sysext merges a directory
        # that carries an extension-release file, for any OS release.
        [for f in [
          {
            path     = "/var/lib/extensions/gpu-operator-crio-hooks/usr/lib/extension-release.d/extension-release.gpu-operator-crio-hooks"
            mode     = 420
            contents = { inline = "ID=_any\n" }
          },
        ] : f if w.runtime == "crio" && lookup(w, "nvidia_sysext", null) != null],
        # A worker built from a Beta or Alpha image would follow that channel,
        # which the image names in /usr/share/flatcar/update.conf. This keeps
        # it on Stable: update-engine never downgrades, so it takes the first
        # Stable release newer than the one it was built from. The image ships
        # an empty /etc/flatcar/update.conf, so the file must overwrite it, or
        # Ignition fails the first boot.
        [for f in [
          {
            path      = "/etc/flatcar/update.conf"
            mode      = 420
            overwrite = true
            contents  = { inline = "GROUP=stable\n" }
          },
        ] : f if local.flatcar_images[local.worker_flatcar[name]].channel != "stable"],
        [
          {
            path = "/etc/kubeadm/join.yaml"
            mode = 384
            contents = { inline = yamlencode({
              apiVersion = "kubeadm.k8s.io/v1beta4"
              kind       = "JoinConfiguration"
              discovery = {
                file              = { kubeConfigPath = "/etc/kubeadm/discovery.conf" }
                tlsBootstrapToken = "${random_string.token_id[name].result}.${random_password.token_secret[name].result}"
              }
              nodeRegistration = {
                name      = name
                criSocket = local.cri_socket[w.runtime]
                kubeletExtraArgs = [
                  { name = "node-ip", value = "${w.ipv4},${w.ipv6}" },
                  { name = "node-labels", value = local.node_labels[name] },
                ]
              }
            }) }
          },
          {
            path = "/etc/kubeadm/discovery.conf"
            mode = 384
            contents = { inline = yamlencode({
              apiVersion = "v1"
              kind       = "Config"
              clusters = [{
                name = "kubernetes"
                cluster = {
                  server                     = local.api_server
                  certificate-authority-data = base64encode(data.kubernetes_config_map_v1.kube_root_ca.data["ca.crt"])
                }
              }]
              contexts        = [{ name = "bootstrap", context = { cluster = "kubernetes", user = "bootstrap" } }]
              current-context = "bootstrap"
              users = [{
                name = "bootstrap"
                user = { token = "${random_string.token_id[name].result}.${random_password.token_secret[name].result}" }
              }]
            }) }
          },
        ],
        [for registry, m in local.registry_mirrors : {
          path = "/etc/containerd/certs.d/${registry}/hosts.toml"
          mode = 420
          contents = { inline = <<-EOT
            server = "${m.upstream}"

            [host."http://${local.registry_cache_host}:${m.port}"]
              capabilities = ["pull", "resolve"]

            [host."${m.upstream}"]
              capabilities = ["pull", "resolve"]
          EOT
          }
        } if w.runtime == "containerd"],
      )
    }

    systemd = {
      units = concat(
        [
          # The data disk. WantedBy, not RequiredBy: a dead HDD leaves the node
          # NotReady (containerd and the kubelet require their mounts) but
          # still reachable over SSH, instead of in emergency mode.
          # commit=60, as on the SSD root and the Ubuntu nodes: one journal
          # commit a minute for writes nobody fsyncs, against ext4's default 5 s,
          # whose commits re-dirtied 40-50 metadata blocks each (2.3-5.3 HDD
          # writes/s per worker, docs/research/2026-12-29-r730-host-io/nodes.md).
          # A crash loses up to 60 s of metadata no program asked to keep.
          {
            name     = "var-mnt-data.mount"
            enabled  = true
            contents = <<-EOT
              [Unit]
              Description=Kubernetes data disk (local-lvm)

              [Mount]
              What=/dev/disk/by-label/kube-data
              Where=${local.data_mount}
              Type=ext4
              Options=noatime,commit=60

              [Install]
              WantedBy=local-fs.target
            EOT
          },
        ],
        [for u in [
          {
            name = "containerd.service"
            dropins = [
              {
                name     = "10-config.conf"
                contents = "[Service]\nExecStart=\nExecStart=/usr/bin/containerd --config /etc/containerd/config.toml\n"
              },
              {
                # "-": a failed read only costs time, never the start.
                name     = "30-prefetch.conf"
                contents = "[Service]\nExecStartPre=-/opt/bin/containerd-prefetch\n"
              },
              {
                name     = "20-data-disk.conf"
                contents = "[Unit]\nRequiresMountsFor=${join(" ", [for d in ["containerd-overlayfs", "containerd-content", "containerd-metadata", "cni-state"] : merge(local.runtime_binds.containerd, local.common_binds)[d].target])}\n"
              },
            ]
          },
        ] : u if w.runtime == "containerd"],
        [for u in [
          {
            # The sysext starts it (multi-user.target Upholds=crio.service).
            # It requires the shared store: a worker without it would pull
            # every image itself, unnoticed.
            name = "crio.service"
            dropins = [{
              name     = "20-data-disk.conf"
              contents = "[Unit]\nRequiresMountsFor=${join(" ", [local.runtime_binds.crio["crio-storage"].target, local.common_binds["cni-state"].target, local.image_store_mount])}\n"
            }]
          },
          {
            # The device is in the VM's args, set by playbooks/pve-host.yml
            # (tag image-store) before the VM's first start.
            name     = local.image_store_unit
            contents = <<-EOT
              [Unit]
              Description=Shared image store (virtio-9p from the Proxmox host)

              [Mount]
              What=image-store
              Where=${local.image_store_mount}
              Type=9p
              # cache=readahead caches file data but asks the host for
              # metadata, so images the host adds show at once; cache=loose
              # kept a stale image list (tested 2026-12-31).
              Options=ro,trans=virtio,version=9p2000.L,cache=readahead,msize=524288
            EOT
          },
        ] : u if w.runtime == "crio"],
        [
          {
            name    = "kubelet.service"
            enabled = true
            dropins = [
              {
                # Without this the kubelet starts before the runtime answers and
                # restarts every 10 s until it does.
                name     = "30-after-${w.runtime}.conf"
                contents = "[Unit]\nWants=${w.runtime}.service\nAfter=${w.runtime}.service\n"
              },
              {
                name     = "40-data-disk.conf"
                contents = "[Unit]\nRequiresMountsFor=${join(" ", [for d in ["kubelet-pods", "log"] : local.common_binds[d].target])}\n"
              },
              {
                # Longer than the graceful node shutdown it runs.
                name     = "50-shutdown.conf"
                contents = "[Service]\nTimeoutStopSec=420s\n"
              },
            ]
          },
          {
            # Joins once: kubeadm writes /etc/kubernetes/kubelet.conf.
            name     = "kubeadm-join.service"
            enabled  = true
            contents = <<-EOT
              [Unit]
              Description=kubeadm join (stacks/k8s-flatcar-workers)
              Wants=network-online.target ${w.runtime}.service
              After=network-online.target ${w.runtime}.service
              ConditionPathExists=!/etc/kubernetes/kubelet.conf

              [Service]
              Type=oneshot
              RemainAfterExit=true
              ExecStart=/usr/bin/kubeadm join --config /etc/kubeadm/join.yaml
              Restart=on-failure
              RestartSec=30

              [Install]
              WantedBy=multi-user.target
            EOT
          },
        ],
        [for u in [
          {
            # Before containerd, after the snapshotter root is mounted:
            # containerd then mounts the boot-critical layers from the SSD.
            name     = "boot-images-bind.service"
            enabled  = true
            contents = <<-EOT
              [Unit]
              Description=Mount SSD copies of boot-critical image layers
              RequiresMountsFor=${local.runtime_binds.containerd["containerd-overlayfs"].target}
              Before=containerd.service

              [Service]
              Type=oneshot
              RemainAfterExit=true
              ExecStart=/opt/bin/boot-images-bind

              [Install]
              WantedBy=containerd.service
            EOT
          },
          {
            name     = "boot-images-sync.service"
            contents = <<-EOT
              [Unit]
              Description=Keep SSD copies of boot-critical image layers
              Wants=containerd.service
              After=containerd.service

              [Service]
              Type=oneshot
              Nice=10
              IOSchedulingClass=idle
              ExecStart=/opt/bin/boot-images-sync
            EOT
          },
          {
            # Hourly is enough: these images change a few times a year.
            name     = "boot-images-sync.timer"
            enabled  = true
            contents = <<-EOT
              [Unit]
              Description=Keep SSD copies of boot-critical image layers

              [Timer]
              OnBootSec=10min
              OnUnitActiveSec=1h

              [Install]
              WantedBy=timers.target
            EOT
          },
        ] : u if w.runtime == "containerd"],
        [for u in [
          { name = "nvidia.service", enabled = true },
        ] : u if lookup(w, "nvidia_sysext", null) != null],
        [
          # kured reboots the node, after the kured-sentinel-gate checks.
          { name = "locksmithd.service", mask = true },
          {
            # As on the Ubuntu nodes (playbooks/k8s-node-tuning.yml): one
            # journal commit a minute for writes nobody fsyncs, and no atime
            # updates for files that are only read.
            name     = "root-remount.service"
            enabled  = true
            contents = <<-EOT
              [Unit]
              Description=Root filesystem: noatime, journal commit every 60 s
              DefaultDependencies=no
              After=systemd-remount-fs.service
              Before=local-fs.target

              [Service]
              Type=oneshot
              RemainAfterExit=true
              ExecStart=/usr/bin/mount -o remount,noatime,commit=60 /

              [Install]
              WantedBy=local-fs.target
            EOT
          },
        ],
        [for dir, b in local.data_binds[name] : {
          name     = local.bind_unit[name][dir]
          enabled  = true
          contents = <<-EOT
            [Unit]
            Description=Bind ${b.target} to the data disk
            Requires=var-mnt-data.mount
            After=var-mnt-data.mount

            [Mount]
            What=${local.data_mount}/${dir}
            Where=${b.target}
            Type=none
            Options=bind

            [Install]
            WantedBy=local-fs.target
          EOT
        }],
      )
    }
  } }
}

data "ct_config" "worker" {
  for_each     = local.workers
  content      = yamlencode(local.butane[each.key])
  strict       = true
  pretty_print = false

  lifecycle {
    precondition {
      condition     = local.kubernetes_sysext_sha256 != null
      error_message = "${local.kubernetes_sysext} is not in the Flatcar sysext bakery's SHA256SUMS yet: a worker cannot be built at the cluster's version. Wait for the bakery (it builds daily)."
    }
    precondition {
      condition     = alltrue(flatten([for binds in local.data_binds : [for b in binds : can(regex("^/[a-z0-9./-]+$", b.target))]]))
      error_message = "data_binds targets may hold only [a-z0-9./-]: bind_unit escapes no other character."
    }
  }
}

resource "proxmox_virtual_environment_file" "ignition" {
  provider     = proxmoxbpg
  for_each     = local.workers
  content_type = "snippets"
  datastore_id = "local"
  node_name    = "pve"

  source_raw {
    data      = data.ct_config.worker[each.key].rendered
    file_name = "${each.key}-ignition.json"
  }
}

resource "proxmox_virtual_environment_vm" "worker" {
  provider    = proxmoxbpg
  for_each    = local.workers
  depends_on  = [terraform_data.image, terraform_data.bootstrap_token]
  name        = each.key
  node_name   = "pve"
  vm_id       = each.value.vmid
  description = "Flatcar Kubernetes worker, generation ${each.value.generation}, Ignition ${local.ignition_fingerprint[each.key]}. Managed by stacks/k8s-flatcar-workers."
  # The token's grants are on this pool, not on /vms/<id>: PVE deletes a VM's
  # /vms/<id> ACLs when it destroys the VM, so a rebuild would lose them.
  # No `tags`: create_vm checks tag rights on /vms/<id> without looking at the
  # pool (PVE::GuestHelpers::assert_tag_permissions), so a tagged create gets
  # 403 (/vms/<id>, VM.Config.Options) from a pool-scoped token.
  pool_id = "k8s-flatcar-workers"

  on_boot = true
  # A CRI-O worker is created stopped: the 9p device for the shared
  # image store goes into its args, which only root@pam may set, so
  # scripts/flatcar-rebuild-worker runs playbooks/pve-host.yml (tag
  # image-store) and starts it. Read at creation only (ignore_changes).
  # A GPU worker likewise: its PCI device goes in with root@pam
  # (playbooks/pve-host.yml, tag worker-gpu).
  started = each.value.runtime == "containerd" && lookup(each.value, "hostpci", null) == null
  # Boot ordering (`startup`) is owned by playbooks/reboot-boot-order.yml:
  # PVE needs Sys.Modify on / to set it, which this stack's token lacks.
  stop_on_destroy = true
  # On destroy PVE frees only volumes owned by this VMID (vm-<vmid>-*,
  # QemuServer.pm destroy_vm); the PVC disks Proxmox CSI hotplugs are owned by
  # VMID 9999 and survive a rebuild.
  delete_unreferenced_disks_on_destroy = true
  # Never restart a node from an apply; a change PVE applies at the next start
  # stays pending until kured or a runbook reboots the node.
  reboot_after_update = false

  bios          = "seabios"
  scsi_hardware = "virtio-scsi-single"

  cpu {
    cores = each.value.cores
    type  = "host"
  }

  memory {
    dedicated = each.value.memory_mb
  }

  operating_system {
    type = "l26"
  }

  agent {
    enabled = true
    wait_for_ip {
      disabled = true
    }
  }

  # OS disk: the boot path.
  disk {
    interface    = "scsi0"
    datastore_id = "ssd"
    import_from  = "local:import/flatcar-${local.worker_flatcar[each.key]}-proxmoxve.qcow2"
    size         = 30
    discard      = "on"
    iothread     = true
    ssd          = true
  }

  # Data disk: image layers, emptyDirs, pod logs. No discard: QEMU counts
  # discards against the 60 MB/s write cap below, and ext4 forgets which free
  # space it trimmed at every mount, so each fstrim after a reboot would spend
  # over an hour of the disk's write budget on 250 GB of free space. The thin
  # volume keeps its high-water mark instead, at most 256 GB per worker.
  disk {
    interface    = "scsi1"
    datastore_id = "local-lvm"
    size         = 256
    discard      = "ignore"
    iothread     = true
    # The same per-VM cap as the Ubuntu nodes' disks on the HDD mirror, so one
    # node's pulls cannot starve every other guest's I/O.
    speed {
      read  = 60
      write = 60
    }
  }

  boot_order = ["scsi0"]

  # The console, for boot timing (`qm terminal`) and break-glass.
  serial_device {
    device = "socket"
  }

  network_device {
    bridge      = "vmbr1"
    vlan_id     = 20
    mac_address = each.value.mac
    model       = "virtio"
    firewall    = false
  }

  # The config drive carries the Ignition config. On the ssd VG, so no boot
  # reads it from the HDD.
  initialization {
    datastore_id      = "ssd"
    user_data_file_id = proxmox_virtual_environment_file.ignition[each.key].id
  }

  lifecycle {
    replace_triggered_by = [terraform_data.generation[each.key]]
    # disk: Proxmox CSI hotplugs PVC disks as scsi2..scsi30. Whenever the
    # provider sees a change in the disk list it deletes every disk the plan
    # does not name (proxmoxtf/resource/vm/vm.go, vmUpdate), which would pull
    # the PVCs out from under running pods. Disks are set at creation only; a
    # disk change is a rebuild.
    # initialization: Ignition runs only at first boot, so a new rendering
    # waits for the next rebuild. The image likewise: Flatcar updates itself.
    # description: it records the Ignition the VM was built from.
    # started, kvm_arguments, hostpci: see `started` above; the args and the
    # PCI device belong to playbooks/pve-host.yml.
    ignore_changes = [disk, initialization, startup, description, started, kvm_arguments, hostpci]
  }
}

# What a worker built now would run: the cluster's version and the bakery's
# checksum for its kubernetes extension.
# Workers built from an older Ignition than this config renders, or before
# the fingerprint was recorded. Rebuild each once, after every pending Butane
# change has landed (runbook, "Rebuild pending workers").
output "rebuild_pending" {
  value = sort([for name, w in local.workers : name if !strcontains(proxmox_virtual_environment_vm.worker[name].description, "Ignition ${local.ignition_fingerprint[name]}.")])
}

output "kubernetes_sysext" {
  value = {
    file   = local.kubernetes_sysext
    sha256 = local.kubernetes_sysext_sha256
  }
}
