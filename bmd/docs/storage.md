# Storage on cloud nodes

> **Status: pilot in progress.** The pilot runs in europe-west4 on
> `gcp-euw4-8c32rspot` (CPU image), europe-west1 (`gcp-euw1-8c32rspot`)
> for the bucket copy. Working and tested: read-only data in both regions
> (buckets `bmd-hpc-data-europe-west4`, main, filled by hand, and
> `-europe-west1`, copied by bmd-ansible `hpc_data_sync`); job output end to
> end on the node (Prolog, 2-minute copy, requeue restore, Epilog). Being
> tested: the pull to on-prem (bmd-ansible `hpc_results_pull`, into
> `/srv/cloud-results` on the login node for now). Not yet: publishing
> from on-prem NFS into the main bucket, the `cli_filter`. Paths marked
> *TBD* are still open.

Diagram: [storage.drawio](storage.drawio) (open in draw.io).

Cloud nodes can't see on-prem storage, and a spot VM's disk is gone when it
is preempted. Data reaches cloud jobs and comes back three ways:

| What | Path | Direction |
|---|---|---|
| **Shared reference data** (datasets, DBs, models) | data bucket per region, mounted read-only on `/mnt/shared` on every cloud node; published as versions (by hand for now, later from NFS) | on-prem → cloud, by admins |
| **A job's own inputs** | `sbcast` from the login node into `/scratch/<jobid>/` (below) | on-prem → cloud, per job, by the user |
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
  the current data version, not the on-prem share.
- **Inputs sent with `sbcast` make the round trip back:** they are in
  `/scratch/<jobid>/`, so they are copied to the bucket and pulled on-prem
  like output. Delete big inputs in the job when done.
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

## Job inputs: sbcast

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

## Who can read what

Users never get Google credentials: the metadata server is blocked for
non-root users by an nftables table of its own (DNS and NTP stay open). Only root on the node copies to and from
buckets. `hpc-slurm-compute-node` has Storage Object User on the results
bucket, so root on any cloud node could read every user's results there;
the same as root on any node reading users' files anyway. Users are kept apart by Unix ownership, the same as on-prem.

## Why not ...

- **Slurm burst buffer (`#BB stage_in/stage_out`, `burst_buffer/lua`).**
  The Lua hooks run in slurmctld on the controller, not on the node, so
  they can't reach the node's local disk. Stage-in runs before the job
  starts, when the cloud VM may not exist yet. Stage-out runs once at the
  end; after a preemption the VM and its disk are already gone, and there's
  no periodic copy. A requeued job lands on a new VM with nothing restored.
  It would also need bucket credentials on the controller. Burst buffers
  assume an always-up shared filesystem; we have per-node disk.
- **Shared filesystem (Filestore etc.).** Cost per region, no cross-region.
- **rsync to an on-prem share in Prolog/Epilog.** Output lost on
  preemption; nodes would need on-prem write access.
- **Per-user service accounts or per-job buckets.** Too complicated, and
  they don't solve users reaching the node's credentials.
- **Storage Transfer Service** for the data sync: `gcloud storage rsync`
  from a Semaphore job is enough.
