# Storage on cloud nodes

> **Status: pilot in progress.** The pilot runs in europe-west4 on
> `gcp-euw4-8c32rspot` (CPU image), europe-west1 (`gcp-euw1-8c32rspot`)
> for the bucket copy. Working and tested: read-only data in both regions
> (buckets `bmd-hpc-data-europe-west4`, main, filled by hand, and
> `-europe-west1`, copied by bmd-ansible `hpc_data_sync`); job output end to
> end on the node (Prolog, 2-minute copy, requeue restore, Epilog). Being
> tested: the pull to on-prem (bmd-ansible `hpc_results_pull`, into
> `/srv/cloud-results` on the login node for now). Not yet: publishing
> from on-prem NFS into the main bucket, the `cli_filter`. Job inputs
> (`#BB_LUA stage_in`): working end to end (jobs 368, 369); requeue, many
> jobs, arrays and large inputs not tested yet. Paths marked *TBD* are
> still open.

Diagram: [storage.drawio](storage.drawio) (open in draw.io).

Cloud nodes can't see on-prem storage, and a spot VM's disk is gone when it
is preempted. Data reaches cloud jobs and comes back three ways:

| What | Path | Direction |
|---|---|---|
| **Shared reference data** (datasets, DBs, models) | data bucket per region, mounted read-only on `/mnt/shared` on every cloud node; published as versions (by hand for now, later from NFS) | on-prem → cloud, by admins |
| **A job's own inputs** | `#BB_LUA stage_in` in the job script: the controller sends the folder to the inputs bucket while the job is pending, the node unpacks it into `/scratch/<jobid>/_inputs/` (below). By hand: `sbcast` | on-prem → cloud, per job, by the user |
| **Outputs** | `/scratch/<jobid>/` → results bucket (every 2 min, at the end, at preemption) → login node pulls into `<dest>/<user>/<jobid>/` (test: `/srv/cloud-results`; later `/mnt/shared/tmp/cloud-results`) | cloud → on-prem, automatic |

## For users

- **Work in `/scratch/$SLURM_JOB_ID`.** It exists on every node of the job
  from the start, is yours (0700), and is the only place that comes back.
  Anything written to `/tmp`, `$HOME` or elsewhere on a cloud node is lost
  when the node goes.
- **Start there.** The directory you submit from (an on-prem path) doesn't
  exist on cloud nodes; Slurm then logs `couldn't chdir ... going to /tmp`
  and starts in `/tmp`. Until the `cli_filter` does it for you, start in
  `/scratch` (it exists on every cloud node) and `cd` into the job's folder:

  ```
  #SBATCH --chdir=/scratch
  #SBATCH -o /scratch/%j/slurm-%j.out
  #SBATCH --open-mode=append
  cd "/scratch/$SLURM_JOB_ID"
  ```

  Interactively: `srun --chdir="/scratch/$SLURM_JOB_ID" ...` from the
  `salloc` shell, and `--chdir=/scratch` on any `srun --jobid ... --overlap`.
- **Keep the log of every run:** a requeued job starts again with the same
  output file, and Slurm empties it unless `--open-mode=append` is set (the
  first run's lines, restored from the bucket, would be overwritten).
- **`/mnt/shared` is read-only** on cloud nodes and has no `tmp`: it is
  the current data version, not the on-prem share. Big files read fast
  from it; indexes, databases and many small files don't: copy or unpack
  those to `/scratch/$SLURM_JOB_ID` first ("Read speed" below).
- **Inputs:** `#BB_LUA stage_in` lines (below) put them in
  `$HPC_INPUTS/<name>/` (`/scratch/<jobid>/_inputs/`), which is never
  copied back. Inputs sent with `sbcast` into `/scratch/<jobid>/` do make
  the round trip back like output; delete big ones in the job when done.
- **Checkpoints:** write to a temporary name and rename when complete; a
  file half-written at copy time is copied half-written. After a requeue
  the job finds its last copied files in `/scratch/$SLURM_JOB_ID` again.
- **Live logs** of a running job, from the login node:
  `srun --jobid <id> --overlap --chdir=/scratch tail -f /scratch/<id>/slurm-<id>.out`
  (an extra step inside the job, on its node; Ctrl-C ends only the `tail`).
  The pulled copy on-prem follows with `tail -F` (capital F: the file is
  replaced, not appended), in chunks every 2-4 minutes.
- **Results** appear in `<dest>/<user>/<jobid>/` on-prem within a few
  minutes, also while the job runs. They are kept there; the bucket copy is
  deleted after 30 days.

## Job inputs: `#BB_LUA stage_in`

One line per input folder in the job script; Slurm sends them before the
job starts, and the job finds them in `$HPC_INPUTS`:

```
#!/bin/bash -l
#SBATCH -p gcp-euw4-8c32rspot
#SBATCH --chdir=/scratch
#SBATCH -o /scratch/%j/slurm-%j.out
#BB_LUA stage_in /mnt/shared/tmp/me/projectA            # → $HPC_INPUTS/projectA/
#BB_LUA stage_in /mnt/shared/tmp/me/params  p2          # second word: the name in $HPC_INPUTS
cd "/scratch/$SLURM_JOB_ID"
my-tool "$HPC_INPUTS/projectA/input.pdb" --params "$HPC_INPUTS/p2/run.yaml"
```

- **What happens:** while the job is pending (reason `BurstBufferStageIn`),
  the controller packs each folder as you (`tar`, with your rights),
  compresses it (`zstd`) and uploads it to `gs://bmd-hpc-inputs` as one
  archive. When the node starts, the Prolog unpacks it, again as you, into
  `/scratch/<jobid>/_inputs/<name>/`. A requeued job gets them again.
- **Sent once per version:** an unchanged folder is found in the bucket and
  not sent again, also by 1000 jobs at once. Any change to the folder
  means the whole folder is sent again (one archive, no partial updates).
- **Wait a minute after editing** inputs before `sbatch`: the controller
  may see the old files for up to a minute (NFS caching) and send the old
  version without complaint.
- **Limits, on purpose:**
  - **100 GB per folder** before compression. Cloud nodes have little
    disk, and moving large data sets to the cloud is not supported. Large
    reference data belongs in the data bucket (`/mnt/shared`, ask the
    admins).
  - Only folders under **`/mnt/shared/tmp`**; links are followed, but must
    stay inside it. At most **10** lines per job.
  - One upload at a time for the whole cluster, capped at 400 Mbit/s
    Mon–Fri 08–18 and 800 Mbit/s otherwise. An upload has about an hour:
    roughly 165 GB compressed in office hours, 330 GB at night. Text
    (PDB, CSV) shrinks 3–5×; already compressed data (`.gz`, images,
    model weights) doesn't.
  - Jobs only on on-prem partitions send nothing; the lines are ignored.
- **Errors:** a bad line rejects the job at `sbatch` with the reason. A
  failed send holds the job with the reason in `squeue` / `scontrol show
  job` (e.g. `projectA: ... is 140G, limit 100G`); fix it, `scancel`,
  submit again. If the node can't unpack the inputs, the job is requeued
  and held, and the node is drained for the admins to look at.
- **Who sees what:** your folder is read only by your own processes;
  archives are under your name in the bucket, and only your job's node
  unpacks them, as you. Root on the controller and on cloud nodes could
  read them, as root can read your files anywhere.

Admin side: bmd-ansible `roles/hpc_inputs_stage` (controller) and
`hpc-scratch-sync start` (node, `roles/hpc_cloud_storage_install`).

## Job inputs by hand: sbcast

`sbcast` sends a file from where the job's shell runs to every node of the
job, through Slurm (login node → slurmd on the node, over the VPN), written
as the user. Nothing to set up.

```
salloc -p gcp-euw4-8c32rspot -N1 -t 2:00:00          # shell stays on the login node
sbcast -f /mnt/shared/tmp/me/input.tar "/scratch/$SLURM_JOB_ID/input.tar"
srun tar -C "/scratch/$SLURM_JOB_ID" -xf "/scratch/$SLURM_JOB_ID/input.tar"
srun --chdir="/scratch/$SLURM_JOB_ID" ./my-simulation
```

- **Interactive:** from the `salloc` shell (it runs on the login node, so
  it sees on-prem files).
- **Batch:** a batch script runs on the cloud node and can't see on-prem
  files, so `sbcast` is run from the login node against the running job:
  `sbcast --jobid <id> file /scratch/<id>/file`; the script waits until its
  input is there (e.g. a marker file sent last).
- **One file per call:** tar folders first. Several calls in parallel
  (`&`, then `wait`) use the uplink better than one. `-C lz4` compresses.
- **No resume, no cache:** a broken transfer starts again, and every job
  sends its inputs again. Speed is the office uplink's.
- For big inputs reused by many jobs, the data bucket (`/mnt/shared`) is
  the better place.

## Read-only data

```
on-prem NFS ──(by hand for now)──► main bucket ──► hpc_data_sync ──► bmd-hpc-data-<region> (every other region)
                                   (europe-west4)                      │  versioned prefix, _READY written last
                                                   cloud node ◄────────┘  gcsfuse, read-only, mounted by root
```

The sync (bmd-ansible `hpc_data_sync`, run by hand or from Semaphore after
publishing) copies the main bucket's newest ready version to each region
that doesn't have it yet, bucket to bucket, `_READY` last (nodes only mount
the newest, so older versions aren't copied). Then it deletes old
versions in every bucket, the main one too: each keeps its newest two
(nodes that booted before the newest still have the one before mounted).
To drop files, publish a new version without them.

Each region has its own copy with the same layout inside:

```
gs://bmd-hpc-data-<region>/v0001/{datasets,db,models}/...
                           v0001/_READY        ← written last; nodes use the newest ready version
```

Nodes don't derive the bucket from their region: the blueprint passes it
as node metadata (`hpc-data-bucket`, from `vars.data_bucket_<region>` via
`node_metadata_<region>`, per nodeset), and the
mount reads that. The region in the name is only for people.

At boot the node mounts the newest ready version on `/mnt/shared`,
read-only for everyone: `gs://<bucket>/v0001/datasets/x` is
`/mnt/shared/datasets/x`. The paths match the on-prem NFS shares
(`/mnt/shared/{datasets,db,models}`), but on cloud nodes all of
`/mnt/shared` is read-only and there is no `/mnt/shared/tmp`: jobs write to
`/scratch/<jobid>`.
A new version reaches only nodes that boot after it is published. slurmd
starts only after the mount: if it fails, the node never registers, the
controller marks it down after `ResumeTimeout` and the job is requeued;
`journalctl -u hpc-data-mount` on the node says why.

Bucket settings: regional, Standard, uniform access, public access
prevention, hierarchical namespace, no versioning, no soft delete (the data
can be rebuilt from NFS). `hpc-slurm-compute-node` has Storage Object
Viewer on it, nothing more.

Users only see files; no `gs://` in their tools.

### Read speed

Measured 2026-12-02 on `gcp-euw4-8c32rspot` (n2-standard-8), random test
data, every node reading the same files. Every read gcsfuse can't answer
from its metadata cache is a request to GCS, about 40-50 ms each: fine for
big sequential reads, slow for small or random ones. Each node gets its own
bandwidth from GCS, so more nodes don't slow each other down.

| Read | 1 node | 10 nodes, each | 10 nodes, total |
|---|---|---|---|
| one big file, 1 reader | 226 MB/s | 192-260 MB/s | 1,900 MB/s |
| one file, 128 KiB blocks (`cp`, `cat`) | 223 MB/s | 215-264 MB/s | 2,100 MB/s |
| 8 files, 8 readers | 1,460 MB/s | 1,000-1,580 MB/s | 10,000 MB/s |
| small files (100 KiB), 1 reader | 26 files/s | 39 files/s | 390 files/s |
| small files, 16 readers | 415 files/s | 614-628 files/s | 6,100 files/s |
| random 4 KiB reads, 1 thread | 20/s (49 ms each) | 20-22/s | 200/s |
| `ls -lR` (stat each file) | 2,400 files/s | 2,300-2,600 files/s | |

For comparison, a Filestore share (Regional, 120 MiB/s read provisioned)
in the same tests: one node about 190 MB/s, but 10 nodes together about
450 MB/s, 46 MB/s each; small files 152/s and random reads 2.4 ms on one
node. Filestore is faster for small and random reads, the bucket for
everything else, and only the bucket keeps its speed as nodes are added.

What follows for jobs:

- **Big files** (FASTA, models, archives): read them directly from
  `/mnt/shared`, from as many nodes as needed.
- **Random-access data** (indexes, databases): copy to
  `/scratch/$SLURM_JOB_ID` first, then use it there. The copy is
  sequential and fast (200+ MB/s, about 1 GB/s with several copies at
  once); after that, reads are local disk speed. The node's disk limits the
  size.
- **Many small files:** keep them as one archive in the bucket and unpack
  to `/scratch`, or read them in parallel (`xargs -P16`).

Not used, kept as an option: gcsfuse's file cache on the local disk
(downloads a file whole on first read, so later random reads are local),
at the cost of scratch space.

## Job output

```
 node (root)                                      bucket gs://bmd-hpc-results/<user>/<jobid>/
 ───────────                                      ──────
 Prolog: create /scratch/<jobid> (user, 0700),
         restore from bucket if requeued    ◄──
 timer, every 2 min                         ──►   copy
 shutdown hook (preemption, ~25 s)          ──►   last copy
 Epilog: final copy, delete local           ──►   (on failure: keep local, timer retries)

 login node (root timer, every 2 min) ◄── pull into <dest>/<user>/<jobid>/   (one way, nothing deleted)
```

The node that runs the job copies it; nothing on-prem copies from nodes.
The bucket mirrors the job's directory (files deleted locally go from the
bucket too). **The pull** (bmd-ansible `hpc_results_pull`, on the login node): every
2 minutes the whole bucket, running and requeued jobs included, is copied
to a root-only staging folder there, then into each user's folder by an
rsync running as that user (root never writes into a folder a user
controls). One way: nothing goes back, nothing is deleted on-prem; the
bucket's 30-day lifecycle cleans the bucket. Live logs of a running job:
`srun --jobid <id> --overlap tail -f /scratch/<id>/slurm-<id>.out`.

**Prolog and Epilog** (`prolog-scratch.sh`, `epilog-scratch.sh`, next to
`slurm.conf` on the controller, pushed to every node by slurmctld) call
the copy script; on-prem nodes skip them. The Prolog runs at allocation
(`PrologFlags=Alloc`) and fails on purpose if the bucket can't be reached:
the node drains and the job is requeued held, instead of starting a
requeued job without its earlier output (the next copy would delete that
output from the bucket). The Epilog never fails.

A requeued job keeps its job id, so the Prolog on the new node
finds its earlier output in the bucket and puts it back: a job that writes
checkpoints resumes from the last one copied. Users should write a
checkpoint under a temporary name and rename it when complete; a file
half-written at copy time is copied half-written.

One bucket for all regions, in europe-west4 (euw1 nodes write across
regions, a small egress cost). Lifecycle: deleted after 30 days, a safety
net for results nobody pulled. `/scratch` is on the boot disk (64 GB CPU,
128 GB GPU, minus the image).

**Multi-node jobs:** every node has its own `/scratch/<jobid>`. The job's
alphabetically first node copies to `<user>/<jobid>/`, every other node to
`<user>/<jobid>/_nodes/<hostname>/`. A directory shared by all nodes of a
job isn't part of this (see the parked `-L sharedfs` idea).

**Root copying from a user's directory:** a user could put a symlink to
`/etc/slurm/slurm.key` in their scratch and have root upload it into their
results. The copy (`hpc-scratch-sync`, bmd-ansible
`hpc_cloud_storage_install`) therefore opens every directory and file
relative to its parent without following links, skips symlinks and
anything but regular files, and copies only files owned by the job's user.
A restore fills a new root-owned directory and hands it to the user only
when done.

**Defaults for users:** a `cli_filter` (Lua) on the login node sets
`--chdir=/scratch/%j` and `--output=/scratch/%j/slurm-%j.out` for jobs on
`gcp*` partitions, unless the user set them. Without it, a cloud job starts
in the submit directory (usually the on-prem home), which doesn't exist on
cloud nodes. It runs as the user, so it's a convenience, not a control.

## Follow one job: where to look

For "my job didn't get its inputs" or "my results aren't there". One job
with an input, from `sbatch` to the end; each step names where to look and
what good looks like. `<id>` is the job ID, `<user>` its user, `<node>` from
`squeue -j <id> -o %N`.

**1. Submit (login node).** `sbatch` runs `slurm_bb_job_process` in
`burst_buffer.lua` inside slurmctld: the `#BB_LUA` lines' text only. A bad
line fails `sbatch` with `stage_in: ...`; no job is created.

```
scontrol show job <id> | grep -iE 'reason|burst'
```

`BurstBuffer=` shows the lines; `BurstBufferState=` moves through
`staging-in` (our upload runs; job PENDING, reason `BurstBufferStageIn`) →
`staged-in` → `pre-run` (node allocated, VM booting) → `running` →
`post-run` → `teardown` → `complete`. Only `staging-in` does real work.
Stuck in `staging-in` or held: step 2's log has the reason.

**2. Stage-in (controller).** slurmctld runs `slurm_bb_data_in` →
`sudo -n hpc-bb-stage in <id> <uid> <script>` as `slurm`.

```
grep hpc-bb-stage /var/log/slurm/slurmctld.log | tail     # job <id>: 1 input(s) ready: <name>
grep hpc-bb-stage /var/log/auth.log | tail -n 3           # slurm ran it through sudo, the exact arguments
```

The helper reads the folder as the user, fingerprints it, and either finds
the archive (`already there`) or uploads it (one at a time, 400/800 Mbit/s).
Working files: `/run/hpc-bb-stage/` (cached token, locks),
`/var/lib/hpc-bb-stage/seen/` (last use per archive).

**3. Inputs bucket (controller).** The archive and the job's manifest:

```
sudo hpc-bb-stage check        # also refreshes the cached token
sudo bash -c 'RCLONE_CONFIG=/dev/null RCLONE_GCS_BUCKET_POLICY_ONLY=true RCLONE_GCS_ACCESS_TOKEN=$(jq -r .token /run/hpc-bb-stage/token.json) rclone lsl :gcs:bmd-hpc-inputs'
sudo bash -c 'RCLONE_CONFIG=/dev/null RCLONE_GCS_BUCKET_POLICY_ONLY=true RCLONE_GCS_ACCESS_TOKEN=$(jq -r .token /run/hpc-bb-stage/token.json) rclone cat :gcs:bmd-hpc-inputs/_jobs/<id>.json'
```

```
gs://bmd-hpc-inputs/
├── <user>/<fingerprint>.tar.zst    one per folder version, shared by all jobs using it
└── _jobs/<id>.json                 per job: user, uid, name → archive
```

**4. Prolog (node, as root).** `hpc-scratch-sync start`: creates
`/scratch/<id>`, restores earlier output if the job was requeued, unpacks
each input as the user into `_inputs/<name>/`, registers the job for the
copy, hands the folder to the user.

```
sudo journalctl -t hpc-prolog | tail     # <id>: input <name> unpacked from gs://bmd-hpc-inputs/<user>/<fingerprint>.tar.zst
sudo cat /var/lib/hpc-scratch-sync/<id>.json
```

As the user, from the login node, while it runs:
`srun --jobid <id> --overlap --chdir=/scratch ls -la /scratch/<id> /scratch/<id>/_inputs`.
A failure here drains the node and requeues the job, held; the log says why.

**5. Copy back (node).** `hpc-scratch-sync.timer` every 2 min (after the
last run ended): changed files of every registered job to the results
bucket, `_inputs/` skipped, deletions mirrored.

```
systemctl list-timers hpc-scratch-sync.timer
sudo journalctl -u hpc-scratch-sync | tail
sudo gcloud storage ls -l gs://bmd-hpc-results/<user>/<id>/      # no _inputs/
```

**6. Pull (login node).** `hpc-results-pull.timer` every 2 min: bucket →
root's staging copy → `<dest>/<user>/<id>/`, written by the user's own
rsync.

```
sudo journalctl -u hpc-results-pull | tail     # pulled ... or failed at step: ...
ls -la /srv/cloud-results/<user>/<id>/         # the user's, 0600/0700, node's mtimes
```

A line written by the job is here after at most about 4 minutes.

**7. End.** The Epilog (`hpc-scratch-sync finish`, `journalctl -t
hpc-epilog` on the node) makes the last copy, then deletes `/scratch/<id>`
with its inputs. Slurm deletes the idle VM later. On the controller,
`hpc-bb-stage-cleanup.timer` (hourly, `journalctl -u hpc-bb-stage-cleanup`)
removes the job's manifest once it has left `squeue` (and is over an hour
old), and archives no live job names, 7 days after their last use.

**Who cleans what:**

| What | Cleaned by | When |
|---|---|---|
| inputs bucket: manifests, archives | controller, `hpc-bb-stage cleanup`, hourly | manifest: job gone from `squeue`, over 1 h old; archive: 7 days unused. Bucket lifecycle 60 days as a backstop |
| `/scratch/<id>` on the node, `_inputs/` included | Epilog | job end, after the last copy |
| the node | Slurm (suspend) | idle for a while |
| results bucket | bucket lifecycle | 30 days after last write |
| on-prem results (`<dest>/<user>/`) | only the user | never automatically |
| on-prem input folders (`/mnt/shared/tmp`) | only the user | never; the controller only reads them |

## Who can read what

Users never get Google credentials: the metadata server is blocked for
non-root users by an nftables table of its own (DNS and NTP stay open). Only root on the node copies to and from
buckets. `hpc-slurm-compute-node` has Storage Object User on the results
bucket, so root on any cloud node could read every user's results there;
the same as root on any node reading users' files anyway. The same goes for
the inputs bucket (nodes can read it; the controller's `hpc-inputs-stage`
token, root only, can write it). Users are kept apart by Unix ownership, the same as on-prem.

## Why not ...

- **Slurm burst buffer for outputs (`stage_out`).** Used for inputs only
  (above): its hooks run on the controller before the job starts, which
  suits sending inputs to a bucket. For outputs it doesn't fit: stage-out
  runs once at the end, after a preemption the VM and its disk are already
  gone, and there's no periodic copy.
- **Shared filesystem (Filestore etc.).** Cost per region, no cross-region.
- **rsync to an on-prem share in Prolog/Epilog.** Output lost on
  preemption; nodes would need on-prem write access.
- **Per-user service accounts or per-job buckets.** Too complicated, and
  they don't solve users reaching the node's credentials.
- **Storage Transfer Service** for the data sync: `gcloud storage rsync`
  from a Semaphore job is enough.
