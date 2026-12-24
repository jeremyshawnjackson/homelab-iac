# Phase 5: GPU workloads on k3s

Status: in progress. Ollama serves `llama3.1:8b` from the GPU node and is the
default runtime. vLLM is deployed next to it at 0 replicas, tested and measured
(section 7). There is one GPU, so only one of them runs at a time.

## Design decisions

| Decision               | Choice                                           | Why                                                                                                      |
| ---------------------- | ------------------------------------------------ | -------------------------------------------------------------------------------------------------------- |
| GPU node memory        | 16 GB, ballooning off                            | Sized from measurements: Ollama's 12 GiB limit plus the system (section 1)                               |
| Inference runtime      | Ollama by default, vLLM on standby               | One GPU, and the device plugin gives it to one pod at a time. A swap is one commit (section 7)           |
| Container images       | On the OS disk, 64 GB on the GPU node            | They stay on the SSD, and vLLM's image takes about 34 GB once unpacked (section 2)                       |
| Model library location | Local volumes on the GPU node's data disk        | Weights are a reproducible cache; a network dependency on the pod start path costs more than it returns  |
| Disk identity          | GPT partition name                               | `/dev/sdb` is whatever the kernel enumerated this boot; `by-partlabel` survives reordering and rebuilds  |
| Volume binding         | `WaitForFirstConsumer`                           | A local volume is reachable from one machine, so the bind must follow the scheduler rather than lead it  |
| Reclaim policy         | `Retain`                                         | Deleting a PVC must not delete the library                                                               |
| Secrets in Git         | SOPS with age                                    | Encrypts values and leaves structure readable, and works outside Kubernetes as well as inside it         |
| Argo CD integration    | Config Management Plugin sidecar                 | Keeps the pinned upstream manifest intact; the plugin arrives as one patch rather than a fork            |
| Runtime namespace      | One `inference` namespace                        | Volume claims and Secrets are namespace-scoped, so both runtimes share a namespace with the claims and token |
| Driver packages        | `nvidia-kernel-open-dkms` + `nvidia-driver-cuda` | The metapackages pull a display stack onto a headless node: 207 packages against 66                      |
| Driver and toolkit     | Ansible on the node, not the Operator            | k3s writes its own containerd configuration; two systems managing one file is the conflict to avoid      |
| Node labels            | GPU Feature Discovery                            | `nvidia.com/` belongs to one owner, and GFD derives the labels from the hardware                         |

## 1. Node memory

The host has 32 GB, reported by the kernel as 31 GiB. The GPU node's share is
not negotiable: VFIO pins the whole guest address space, so its memory is
resident from boot and cannot be swapped or reclaimed under pressure. The other
two VMs are sized around that reservation.

| VM           | Memory | Notes                                       |
| ------------ | ------ | ------------------------------------------- |
| `gpu-node`   | 16 GB  | Pinned by VFIO. Sized from measurements     |
| `k3s-server` | 6 GB   | Control plane, Argo CD, observability stack |
| `mgmt`       | 2 GB   | Ansible and `kubectl`, no workload          |

The original 20 GB allocation allowed for a 30B mixture-of-experts model.
About half of its 18.6 GB of weights would have to stay in system RAM,
leaving four CPU cores and DDR4-2133 memory to handle part of the inference
workload. At the load rate measured in section 2, the model would take
four to five minutes to start.

Phase 5 now focuses on models that fit entirely in the GPU's 10 GB of VRAM.
That rules out the 30B model and removes the only planned use for llama.cpp,
which was to split inference between the CPU and GPU.

The tests put the requirement well below 20 GB, so the node now has 16 GB. Only
one runtime runs at a time, and the larger of the two is Ollama, not vLLM:

| Use                                       | Memory  |
| ----------------------------------------- | ------- |
| Ollama, with its 8 GiB prompt cache full  | 8.7 GiB |
| vLLM, peak during its first start         | 3.6 GiB |
| OS, k3s agent and GPU Operator pods       | 1.4 GiB |

16 GB holds Ollama's 12 GiB limit and the system. With the prompt cache full,
that leaves 5 to 6 GiB for page cache. The 4 GB this frees on the host is for
the observability stack. Going lower would mean capping Ollama's prompt cache
first.

Ballooning is off everywhere, which has a consequence worth stating: QEMU's
resident size is a high-water mark. Without a balloon driver a guest that frees
memory keeps those pages as page cache, so they stay faulted in and the
hypervisor never gets them back. Steady-state host usage is therefore the sum
of the allocations plus roughly 1.7 GB of QEMU and Proxmox overhead, near 25.7
of the 31 GiB available.

The pressure point is starting the GPU node, where VFIO demands all 16 GB at
once and the start fails if the host cannot produce it. After a full shutdown
the nodes are started GPU first, while the host is empty. The k3s agent retries
its connection, so it does not matter that the server is not up yet.

```bash
qm start 202 && sleep 30 && qm start 201 && sleep 20 && qm start 200
```

## 2. Where the model library lives

The GPU node carries a 200 GB disk on the host's SSHD, separate from the 64 GB
OS disk on the SSD. The question this phase settles is whether the model
library belongs there or on the NAS over NFS.

|                           | Local disk      | NFS from the NAS                     |
| ------------------------- | --------------- | ------------------------------------ |
| Sequential read           | ~190 MB/s       | ~110 MB/s, capped by the 1 Gb/s link |
| Est. read time for 4.9 GB | ~26 s           | ~45 s                                |
| Survives node loss        | No              | Yes                                  |
| Pod start depends on      | The node itself | The node and the NAS                 |

After a reboot, `llama3.1:8b` took 73 seconds to load from the local disk.
That works out to about 67 MB/s, well below the disk's sequential read
speed of 190 MB/s.

The argument that usually decides this is survivability, and here it carries
less weight than it appears to. Model weights are a reproducible cache: losing
them costs the time to pull them again from an upstream registry, not
information. Against that, NFS puts the NAS on the pod start path, so a NAS
reboot turns every inference pod into `ContainerCreating`. A GPU-bound workload
acquiring a network dependency for its hot path is the wrong trade, so the
library stays local.

### Claiming the disk

Terraform attaches the disk as a bare block device. `roles/model_storage`
partitions, formats and mounts it, and identifies it by what it is rather than
by a name the kernel assigns at enumeration time. The role asserts that exactly
one unpartitioned disk of the expected size is present and refuses to act
otherwise, because the failure mode of guessing is partitioning the OS disk.

A GPT partition name gives the disk a stable handle afterwards, so
`/dev/disk/by-partlabel/modellib` is what `/etc/fstab` refers to. Two details
in the role carry reasoning worth keeping:

- `mkfs.ext4 -m 1` drops the root-reserved block count from 5% to 1%. That
  reserve lets root still write on a full root filesystem, which a data-only
  volume does not need, and 5% of 200 GB is ~8 GB.
- The mount has no `nofail`. If the disk is absent, the node must not boot into
  a state where the local volume paths resolve to empty directories on the
  OS disk and Kubernetes begins filling it. A VM that stops at the console is
  the louder and more recoverable of the two failures.

ext4 rather than XFS: XFS's advantage on large files comes from parallel
allocation across allocation groups, which pays off on fast multi-queue
storage. One spinning disk does not provide the parallelism for that to matter.

### Exporting it to the cluster

Two directories on the one filesystem, each a `PersistentVolume` in the
`model-library` StorageClass.

| Volume                      | Path                          | Consumers               |
| --------------------------- | ----------------------------- | ----------------------- |
| `model-library-ollama`      | `/var/lib/models/ollama`      | Ollama's own blob store |
| `model-library-huggingface` | `/var/lib/models/huggingface` | vLLM                    |

The split follows the distribution model rather than the runtime. Ollama serves
models from its own registry and stores them in its own directory layout.
vLLM reads models from the Hugging Face cache.

`volumeBindingMode: WaitForFirstConsumer` is what makes a local volume safe.
Binding immediately would claim a PV before the scheduler has chosen a node,
and a local volume is reachable from exactly one machine. Deferring the bind
until a pod is scheduled lets the volume's node affinity constrain placement
instead of contradicting it. That affinity is written against
`kubernetes.io/hostname` rather than the GPU label, because the disk is in one
specific machine and a second GPU node would match the label without holding
the data.

Capacity on a local volume is advisory. Both volumes are directories on one
filesystem, so neither figure is enforced and either can fill the disk. Real
isolation would mean a logical volume per PV, which buys enforcement at the
cost of fixing the split at format time.

### Why the OS disk is 64 GB

Container images live on the OS disk. vLLM's image is 10 GB compressed, and
containerd keeps the compressed layers as well as the unpacked files, so it
takes about 34 GB. The original 32 GB disk had 17 GB free.

Moving containerd to the data disk would have avoided the resize, but put every
image on the slower SSHD, next to the weights. Growing the SSD disk was the
smaller change. Terraform resizes the virtual disk; the partition and the
filesystem were then grown online:

```bash
findmnt -no SOURCE /    # /dev/sda1 on that boot
sudo growpart /dev/sda 1
sudo resize2fs /dev/sda1
```

Check the name first. After the next reboot the two disks had swapped, and
`/dev/sda` was the model library.

With both runtimes' images present, `/` is 79% full with 14 GB free, so a new
vLLM image does not fit next to the old one. Before a version bump, set vLLM to
0 replicas and remove the old image on `gpu-node`:

```bash
sudo k3s crictl rmi docker.io/vllm/vllm-openai:v0.35.0
```

By default the kubelet also deletes unused images once the disk is 85% full, and
the standby runtime's image counts as unused. The cost is another download.

## 3. Secrets

Meta's own Llama 3.1 repositories are gated, so pulling from them needs a
Hugging Face token inside the cluster. The 4-bit build vLLM serves is a
community conversion that is not gated, so nothing deployed today depends on
the token. It stays for gated models. Downloading by hand would avoid the
problem at the cost of making a rebuild unreproducible, which is the property
this repository exists to have.

A Kubernetes `Secret` is base64, not encryption, so committing one publishes
it. The two candidates for fixing that are Sealed Secrets and SOPS.

|                     | SOPS with age                                              | Sealed Secrets                              |
| ------------------- | ---------------------------------------------------------- | ------------------------------------------- |
| Reach               | Kubernetes, Docker, Ansible, Terraform, a shell            | Kubernetes only                             |
| Running services    | none, a CLI                                                | one controller                              |
| Argo CD integration | a plugin sidecar                                           | none, a `SealedSecret` is a custom resource |
| Key backends        | age, and any of AWS KMS, Azure Key Vault, GCP KMS or Vault | its own generated keypair                   |

SOPS wins on the first and last rows. The same encrypted files and the same
workflow survive a move to a cloud key manager, where `.sops.yaml` names a KMS
key instead of an age recipient and the trust anchor becomes a managed identity
rather than a file. Sealed Secrets is simpler to wire into Argo CD and has
nothing to offer outside a cluster.

SOPS encrypts values and leaves keys readable, so a diff shows which secret
changed without showing what it changed to:

```yaml
stringData:
  token: ENC[AES256_GCM,data:KKz+...,iv:...,tag:...,type:str]
```

`.sops.yaml` binds a path to a recipient, so a recipient is never typed on the
command line and a new secret cannot be encrypted to the wrong key by accident.
Encryption needs only the public half, so adding a secret requires no access to
the key that reads them.

### The plugin

Argo CD's repo server picks a tool to turn a directory into manifests:
Kustomize for a `kustomization.yaml`, Helm for a `Chart.yaml`, otherwise it
reads the files. A Config Management Plugin replaces that step, and the
upstream repo server already ships the scaffolding for one: a `copyutil`
initContainer that places `argocd-cmp-server` in `/var/run/argocd`, and the
`var-files` and `plugins` volumes. The patch adds a sidecar and three volumes.

Three details in it carry reasoning:

- The sidecar uses the Debian variant of the sops image. Its entrypoint is a
  glibc binary from Argo CD's image executed inside the sops container, so an
  Alpine base would fail to start it against musl.
- The plugin declares no `discover` block, so it runs only where an Application
  names it. Discovery would let the plugin claim a directory of ordinary
  manifests and make it responsible for generating all of them.
- The patch is applied separately from the pinned upstream manifest rather than
  forked into it, so bumping `argocd_version` cannot silently drop the sidecar.

### The bootstrap exception

The age identity cannot be committed, because decrypting it would require
itself. It is created once with `kubectl` and the role asserts it exists,
failing with the command to run, because the alternative is a private key in a
playbook. That makes two imperative objects in the cluster's lifetime: the root
Application and this key. Both are roots of trust, and nothing else is exempt.

The identity lives in three places: the control node, where a human runs sops;
a `Secret` the plugin reads; and the workstation's secret vault, which is the
only copy that survives losing both. Losing all three makes every encrypted
file in the repository's history permanently unreadable.

## 4. The NVIDIA stack

Four layers, three of which this repository owns.

| Layer                      | What it does                                                                                       | Owned by            |
| -------------------------- | -------------------------------------------------------------------------------------------------- | ------------------- |
| Driver                     | Binds the passed-through card, provides `libcuda` and `libnvidia-ml`                               | `roles/gpu_runtime` |
| Container toolkit          | Generates the CDI spec and OCI hook that inject device nodes and driver libraries into a container | `roles/gpu_runtime` |
| containerd runtime handler | Lets a pod ask for the NVIDIA runtime                                                              | k3s, at startup     |
| GPU Operator               | Device plugin, feature discovery, DCGM exporter, validator                                         | Argo CD             |

The third layer needs no configuration and is the reason `gpu_runtime` runs
before `k3s_agent`. k3s scans `PATH` for `nvidia-container-runtime` when it
starts and writes a matching handler into its containerd config template. It
does that at startup only, so a toolkit installed afterwards stays invisible
until the agent restarts.

### The clock cap

Phase 3 settled on a 1650 MHz core clock: 27% less power for 2.8% less speed.
The driver holds that range as runtime state, so `gpu_runtime` installs a
systemd unit, `gpu-clock-cap`, that sets it at boot before k3s starts. The
range is `gpu_clock_min_mhz` and `gpu_clock_max_mhz` in
`group_vars/k3s_gpu.yml`.

The range is also lost if the driver unloads, which it can do whenever nothing
has the card open. The unit therefore requires `nvidia-persistenced`, which
keeps the driver loaded, and is restarted along with it.

### What the Operator is for

A single node with a single card does not need an operator. The device plugin
alone would advertise the GPU, and that is most of the value. It earns its
place for two other reasons: it is what a production GPU fleet runs, and it
brings DCGM exporter, GPU Feature Discovery and a validator as one versioned
unit rather than as three things to wire up separately.

It is deployed with `driver.enabled=false` and `toolkit.enabled=false`, because
Ansible owns both and k3s owns the containerd configuration. `migManager` is
off as well: GA102 has no MIG support, which is an A30, A100 and H100 feature,
so leaving it enabled means running a component that can never succeed.

### Tolerations, twice

Every DaemonSet the Operator ships has to tolerate the GPU node's taint, or
none of them land on the only node with a card and the Operator reports healthy
while doing nothing. NFD arrives as a subchart with its own values tree, so the
same toleration has to be set again under `node-feature-discovery.worker`.
Without that one the node is never labelled and the device plugin has nothing
to key off.

These tolerations do not pin anything to the GPU node. An untainted node needs
no toleration, so the DaemonSets still run on the server node as well.

### One owner per label

GPU Feature Discovery derives node labels from the hardware and writes them
into the `nvidia.com/` namespace:

```
nvidia.com/gpu.product=NVIDIA-GeForce-RTX-3080
nvidia.com/gpu.memory=10240
nvidia.com/gpu.compute.major=8
nvidia.com/gpu.family=ampere
nvidia.com/cuda.driver-version.full=620.70.06
nvidia.com/cuda.runtime-version.full=13.5
```

That namespace has one writer. Ansible applies the taint, which schedules, and
publishes no labels, which describe. A node that loses its card then reports
the truth from the only component able to see it, rather than being told
otherwise by a playbook that cannot.

The GPU reaches the scheduler as a countable resource:

```
nvidia.com/gpu: "1"
```

A workload asks for it in `resources.limits` and tolerates the taint. The
scheduler places it where one exists, which is how the card gets used rather
than merely attached.

## 5. Known gaps

| Gap                                                                     | Consequence                                                                                                                                                                                                                                                                            | Addressed in |
| ----------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------ |
| The data disk is declared inside the VM resource                        | `terraform -replace` on the GPU node destroys the library. Recovery is a re-download, which is the reason the library is treated as a cache                                                                                                                                            | Phase 8      |
| Local volume capacity is not enforced                                   | One workload can fill the disk and starve the others                                                                                                                                                                                                                                   | Backlog      |
| The driver version cannot be pinned across time                         | NVIDIA keeps every `cuda-drivers` package but ships only the newest `nvidia-open`, which declares `Breaks` against earlier ones. An older driver is present in the repository and still uninstallable, so a node rebuilt later needs the pin bumped. A local package mirror is the fix | Backlog      |
| The age identity is a long-lived key in the cluster                     | A compromised repo server yields the key to every secret in the repository's history, rather than a scoped and revocable credential                                                                                                                                                    | Backlog      |
| The control node holds both the age identity and the cluster kubeconfig | One host compromise reads every secret and reaches the API server                                                                                                                                                                                                                      | Backlog      |

## 6. Status

Deploying Ollama failed at the image pull, on the GPU node and then on the
server node, at a different layer each time:

```bash
crictl pull ollama/ollama:0.40.15
# unpigz: crc32 mismatch
# archive/tar: invalid tar header
```

containerd verifies every layer against its digest, which is what made a previously silent fault into a visible one.

A write-verify loop on the Proxmox host reproduced the corruption away from
Kubernetes, and the same loop against tmpfs reproduced it with no block device
involved, which placed the fault in memory rather than storage:

```bash
dd if=/dev/urandom bs=1M count=3000 | tee /mnt/pve/bulk/t.bin | sha256sum
sync /mnt/pve/bulk/t.bin; echo 3 > /proc/sys/vm/drop_caches
sha256sum /mnt/pve/bulk/t.bin
```

Direct verification named the cause. Both DIMMs fail in either slot at stock
DDR4-2133, while a third-party module passes the same test in the same slot:

```bash
stress-ng --vm 4 --vm-bytes 11G --vm-method all --verify --timeout 420s
# 2.75G per worker, 11G total, sized to leave the host headroom
```

Nothing appeared in SMART, EDAC or the kernel log, since this platform has no
ECC. Errors surfaced only once the host was close to fully committed, so a 3 GB
image pull reached them while the smaller writes around it did not.

The pair went back under warranty, and the host ran on a single 16 GB stick
until the replacement arrived. The new pair was verified on 2026-12-23 at stock
DDR4-2133, before the cluster was returned to service:

| Test                                 | Coverage                 | Result                             |
| ------------------------------------ | ------------------------ | ---------------------------------- |
| Memtest86+ 7.20                      | 31.8 GB, 4 threads       | 17 passes, 0 errors in 25 h 16 min |
| `stress-ng --vm-method all --verify` | 26 GB, 4 workers, 1 hour | 4 passed, 0 failed                 |

```bash
stress-ng --vm 4 --vm-bytes 26G --vm-method all --verify --timeout 1h --metrics-brief
# 6.5G per worker, 26G total, run with all guests stopped
```

Both were run because Memtest86+ alone had not been enough: the faulty pair
passed 19 passes of it in Phase 3, and `stress-ng` is what caught it here.

After the host was back up to 32 GB of RAM, the same image downloaded
successfully on 2026-12-24. The 3.39 GB download took 58 seconds, and every
layer matched its digest. Ollama reported `library=CUDA compute=8.6` and
loaded all 33 layers of `llama3.1:8b` onto the GPU.

### The Phase 3 memory leak is a cache

In Phase 3, `llama-server` used more memory with each request until the
kernel killed the process on run 39. On a VM with 7.7 GB of RAM, this
looked like a memory leak.

The Phase 5 test repeated the same prompt 57 times against a single
`llama-server` process running Ollama 0.40.15. With the container's memory
limit set to 12 GiB, anonymous memory use leveled off by run 49.

| Runs     | `llama-server` anonymous memory                |
| -------- | ---------------------------------------------- |
| 1        | 572 MiB                                        |
| 3 to 47  | 936 to 8390 MiB, up about 170 MiB per run      |
| 49 to 57 | 8613 to 8727 MiB                               |

`llama-server` caches processed prompts in system RAM so it can reuse them
when a conversation resumes. The logs show that the cache defaults to
8192 MiB and evicts the oldest entry when it needs space.

```
srv    load_model: prompt cache is enabled, size limit: 8192 MiB
srv         alloc:  - making room for prompt cache entry, removing oldest entry
```

Memory use stabilized as soon as `llama-server` began evicting entries.
The Phase 3 VM had less RAM than the cache limit, so it ran out of memory
before eviction could begin.

All 57 requests succeeded. The pod ran without restarting, and the cgroup
recorded no OOM kills. With its clock capped at 1650 MHz, the GPU sustained
100 to 114 tokens/s. Temperature peaked at 61 °C and power draw at 267 W.

During long runs, the container's total memory use stays at the 12 GiB
limit because the kernel uses the remaining space for page cache. The
kernel can reclaim those pages as needed, so memory alerts should track
anonymous memory use.

With the prompt cache full, Ollama's two processes used about 8.7 GiB of
anonymous memory in total. That leaves enough room under the 12 GiB
container limit for models that fit entirely in VRAM.

## 7. vLLM

vLLM 0.35.0 serves a 4-bit AWQ build of Llama 3.1 8B as `llama-3.1-8b`, through
an OpenAI-compatible API on port 8000. Ollama is the simpler runtime for one
user. vLLM is here for concurrency: it batches requests, so total throughput
grows with the number of clients.

All figures below were measured on 2026-12-24 with the GPU clock capped at
1650 MHz. The client ran on `k3s-server`, so it did not compete with vLLM for
CPU.

### Startup

| Start                          | Container start to ready | Notes                                    |
| ------------------------------ | ------------------------ | ---------------------------------------- |
| First                          | 3 min 12 s               | Includes 88 s downloading the weights    |
| Restart, weights in page cache | 1 min 30 s               | Weights load in 6 s                      |
| Restart, page cache empty      | 2 min 19 s               | Weights load in 38 s. Close to a reboot  |

The first start also spent 4 min 37 s pulling the image. About 30 s of every
start is `torch.compile`. Its cache is inside the container, not on the volume,
so it is rebuilt each time.

### Throughput

Each request had an 84-token prompt and generated 512 tokens. Every prompt was
unique, so the prefix cache could not help.

| Concurrent requests | Total tokens/s | Tokens/s per request | Median time to first token |
| ------------------- | -------------- | -------------------- | -------------------------- |
| 1                   | 117            | 118                  | 0.04 s                     |
| 2                   | 229            | 116                  | 0.07 s                     |
| 4                   | 440            | 113                  | 0.12 s                     |
| 8                   | 826            | 108                  | 0.21 s                     |
| 16                  | 1489           | 99                   | 0.40 s                     |

At 16 concurrent requests, total throughput is 12.8 times that of one request,
and each request still runs at 84% of its solo speed.

For a single request the two runtimes are close: Ollama generated 114 to 115
tokens/s right after these tests, and 100 to 115 across all Phase 5 runs. It is
not a like-for-like comparison. Ollama runs a Q4_K_M GGUF file and vLLM an AWQ
INT4 build, which are different 4-bit formats with different output quality.
Ollama was not tested with concurrent requests.

### Memory

| Resource                   | Measured                                     |
| -------------------------- | -------------------------------------------- |
| VRAM                       | 7,841 MiB when ready, 8,129 MiB at most      |
| KV cache                   | 1.88 GiB, 15,360 tokens                      |
| Anonymous memory, peak     | 3.6 GiB, during the first start              |
| Anonymous memory, loaded   | 3.2 GiB, no growth under load                |

The memory limit is 6 GiB. Startup and throughput were tested again under it,
with the same speed and no OOM kills.

The KV cache is the real limit on concurrency. All running requests share its
15,360 tokens, which is fewer than two full 8,192-token contexts. With
2,554-token prompts, about five requests ran at once and the rest queued:

| Concurrent requests | Total tokens/s | Median time to first token | Failed |
| ------------------- | -------------- | -------------------------- | ------ |
| 4                   | 179            | 2.1 s                      | 0      |
| 16                  | 181            | 15.8 s                     | 0      |

Many short requests suit this card. Many long ones only make a longer queue.

### Swapping runtimes

Change both replica counts in one commit:

| File                                          | Ollama active | vLLM active   |
| --------------------------------------------- | ------------- | ------------- |
| `kubernetes/workloads/ollama/deployment.yaml` | `replicas: 1` | `replicas: 0` |
| `kubernetes/workloads/vllm/deployment.yaml`   | `replicas: 0` | `replicas: 1` |

After the push, Argo CD applies it at its next poll. To apply it right away, on
`mgmt`:

```bash
kubectl -n argocd annotate application ollama vllm argocd.argoproj.io/refresh=normal --overwrite
kubectl -n inference get pods -w
```

`kubectl scale` does not work for this, because Argo CD puts the count from Git
back. The new pod may show `FailedScheduling` for a moment, until the old one
releases the GPU. Ollama is ready within seconds, but its first request waits
about 74 s for the model to load from disk.
