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
| **A job's own inputs** | `#BB_LUA stage_in` in the job script: the controller sends the folder to the inputs bucket while the job is pending, the node unpacks it into `/scratch/<jobid>/_inputs/` (below) | on-prem → cloud, per job, by the user |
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
  copied back. Anything else you put into `/scratch/<jobid>/` makes the
  round trip back like output; delete big copies in the job when done.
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

Measured 2026-12-02, the same test on both: the data bucket over gcsfuse
on `gcp-euw4-8c32rspot` (n2-standard-8), and for comparison a Filestore
share (Regional tier, europe-west4, 120 MiB/s read and 12,000 read IOPS
provisioned) over NFS 4.1 on n2 nodes of another cluster in the same VPC.
Random test data; on 10 nodes every node reads the same files at the same
time. Per node: slowest-fastest node.

| Read | Bucket, 1 node | Filestore, 1 node | Bucket, 10 nodes: total (per node) | Filestore, 10 nodes: total (per node) | Better |
|---|---|---|---|---|---|
| one big file, 1 reader, 16 MiB blocks | 226 MB/s | 189 MB/s | **1,918 MB/s** (192-260) | 455 MB/s (46-47) | bucket, 4× at 10 nodes |
| one file, 128 KiB blocks (`cp`, `cat`) | **223 MB/s** | 75 MB/s | **2,147 MB/s** (215-264) | 453 MB/s (45-48) | bucket, 3-5× |
| 8 files, 8 readers per node | **1,458 MB/s** | 517 MB/s | **10,077 MB/s** (1,009-1,583) | 403 MB/s (40-50) | bucket, 3× / 25× |
| small files (100 KiB), 1 reader per node | 26 files/s | **152 files/s** | 386 files/s (39) | **1,188 files/s** (119) | Filestore, 3-6× |
| small files, 16 readers per node | 415 files/s | **1,733 files/s** | **6,137 files/s** (614-628) | 3,031 files/s (303-305) | Filestore on 1 node, bucket on 10 |
| random 4 KiB reads, 1 thread per node | 20/s (49 ms each) | **414/s (2.4 ms)** | 203/s (20-22) | **3,716/s** (374-472) | Filestore, 18-20× |
| `ls -lR` (stat each file) | **2,395 files/s** | 728 files/s | (2,256-2,628) | (722-5,391) | bucket, 3× |

What the numbers show:

- **The bucket scales, Filestore doesn't.** Each node gets its own
  bandwidth from GCS: 10 nodes read 10× as much as one, and each node as
  fast as alone. Filestore's throughput is one fixed amount shared by all
  clients: 10 nodes got about 450 MB/s together, 46 MB/s each, and more
  nodes would get less each. Its provisioned 120 MiB/s (126 MB/s) is the
  sustained figure; everything above it came from Filestore's own cache
  (the same files had been read shortly before).
- **Filestore is better for small and random reads.** Every read gcsfuse
  can't answer from its metadata cache is a request to GCS, about 40-50 ms
  each; over NFS it's 2-7 ms. Parallel readers hide most of it for small
  files (16 readers: 15× faster on the bucket), not for random reads in one
  file.
- **The bucket's metadata is fast** (`ls`, `stat`): a published version
  never changes, so nodes cache it for good.
- On that NFS mount, programs reading in 128 KiB blocks got 40% of what
  16 MiB blocks got: the kernel's default NFS read-ahead (128 KiB) is too
  small. gcsfuse reads ahead on its own and doesn't care.
- **Cost:** the bucket costs its storage, and reads inside the region are
  free. Filestore costs its provisioned capacity, used or not, and more
  speed means a bigger instance. It's one region only; the bucket is
  copied per region already (`hpc_data_sync`).

Chosen: the bucket. Its weak spot, small and random reads, has a cheap way
around (below); Filestore's, the fixed total speed, doesn't.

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

This section walks one cloud job with an input folder from `sbatch` to the
end. Each step says what is happening behind the scenes, how you can see
it, what a good result looks like and what to do when it doesn't. You need
nothing beyond a shell on the login node; the admin part at the end is for
when a step fails and the reason isn't clear.

### The big picture

```
            you submit        job waits          node starts      job runs              job ends
            ──────────        ─────────          ───────────      ────────              ────────
squeue:                       PD                 CF               R                     (gone)

controller  checks the        sends your input
            #BB_LUA lines     folder to the
                              cloud (once per
                              folder version)

cloud node                                       creates          copies /scratch/<id>  last copy, then
                                                 /scratch/<id>,   to the cloud every    deletes
                                                 unpacks inputs   2 minutes             /scratch/<id>

login node                                                        results appear in /srv/cloud-results/<you>/<id>/
                                                                  (also while the job still runs)
```

`squeue` shows the job's state in the `ST` column. The ones you'll see on
cloud partitions:

| `ST` | Means | Typical time |
|---|---|---|
| `PD` (pending) | waiting: for its inputs to be sent, or for a free node | inputs: seconds if unchanged since the last job, else size ÷ about 50 MB/s in office hours |
| `CF` (configuring) | a cloud VM is being started for the job | 1-3 minutes |
| `R` (running) | your script runs on the cloud node | your job |
| `CG` (completing) | the job ended; the last copy of `/scratch` is being made | seconds |

### The example job

A folder with one file, and a job that reads it and writes one result.
Paste on the login node, as yourself; it fills in your user name:

```
mkdir -p /mnt/shared/tmp/$USER/bbdemo
echo "hello from on-prem" > /mnt/shared/tmp/$USER/bbdemo/hello.txt
cat > bbdemo.sh <<EOF
#!/bin/bash
#SBATCH -p gcp-euw4-8c32rspot
#SBATCH -t 10
#SBATCH --chdir=/scratch
#SBATCH -o /scratch/%j/out.txt
#BB_LUA stage_in /mnt/shared/tmp/$USER/bbdemo
cd "/scratch/\$SLURM_JOB_ID"
cat "\$HPC_INPUTS/bbdemo/hello.txt"
echo "hello back from \$(hostname)" > result.txt
sleep 300
EOF
cat bbdemo.sh
```

The `#SBATCH` lines are options for Slurm: partition, time limit in
minutes, the folder the job starts in, and where the job's printed output
goes. The `#BB_LUA stage_in` line is ours: "send this folder with the
job". Slurm doesn't expand variables in these lines, so the path must be
written out; the `cat > bbdemo.sh` above does that for you. The `sleep`
only keeps the job running long enough to look at it.

### 1. Submit

```
id=$(sbatch --parsable bbdemo.sh); echo "job $id"
```

`--parsable` makes `sbatch` print only the job ID, so it lands in `$id`
and every command below works as written in the same shell.

Before the job is even created, the controller checks the `#BB_LUA` lines
(only their text, not the folder yet). A bad line means no job: `sbatch`
fails at once with a message containing `stage_in:` and the reason, for
example the folder is not under `/mnt/shared/tmp`, or two inputs have the
same name. Fix the line and submit again.

### 2. Waiting for the inputs

```
squeue -j $id
scontrol show job $id | grep -E 'JobState|Reason|BurstBuffer'
```

Good, while the folder is being sent:

```
   JobState=PENDING Reason=BurstBufferStageIn ...
   BurstBuffer=#BB_LUA stage_in /mnt/shared/tmp/you/bbdemo
   BurstBufferState=staging-in
```

What happens: the controller lists your folder (as you, with your
rights), and if this exact version is already in the inputs bucket, it's
done in seconds. Otherwise it packs and compresses the folder and uploads
it as one archive. Only one upload runs at a time for the whole cluster,
so a big upload from someone else makes you wait too.

`BurstBufferState` then moves on by itself: `staged-in` (inputs are in the
cloud) → `pre-run` (a node is being started) → `running` → `post-run` →
`teardown` → `complete`. Only `staging-in` does real work; the rest are
Slurm's bookkeeping.

If it goes wrong, the job stays `PENDING` but is **held**, and `Reason`
carries our message, e.g. `.../bbdemo is 140.0G, limit 100.0G` or
`Permission denied`. A held job never starts by itself. Fix the cause,
then `scancel $id` and submit again. Common reasons are in the table under
"When something goes wrong" below.

### 3. The node starts

```
squeue -j $id
```

The job is `CF` while a cloud VM is created for it (1-3 minutes; longer
if Google has no spot capacity, then Slurm retries by itself). When the VM
is up, before your script runs, the node prepares the job's folder:

- creates `/scratch/<id>/` (yours only, mode 0700);
- if the job ran before and was requeued, puts back what it had written;
- downloads your input archive and unpacks it, as you, into
  `/scratch/<id>/_inputs/bbdemo/`. `$HPC_INPUTS` in your job points to
  `/scratch/<id>/_inputs`.

If this fails, the job goes back to `PD`, held, with reason
`launch failed requeued held`, and the node is taken out of use for the
admins to look at. That's not something you can fix; send the admins the
job ID.

### 4. The job runs

```
squeue -j $id                      # ST is R, NODELIST shows the node, e.g. gcp-8c32rspoteuw4-0
srun --jobid $id --overlap --chdir=/scratch ls -la /scratch/$id /scratch/$id/_inputs/bbdemo
srun --jobid $id --overlap --chdir=/scratch cat /scratch/$id/out.txt
```

`srun --jobid $id --overlap` runs one command inside your running job, on
its node, and prints the result on the login node. That's how you look
into `/scratch` on a cloud node: you can't `ssh` there. Good:

```
/scratch/1234:
drwx------ ... you  ... .
drwxr-xr-x ... root ... _inputs
-rw-r--r-- ... you  ... out.txt
-rw-r--r-- ... you  ... result.txt
/scratch/1234/_inputs/bbdemo:
-rw-r--r-- ... you  ... hello.txt
```

and `out.txt` contains `hello from on-prem`. To follow the output live:
`srun --jobid $id --overlap --chdir=/scratch tail -f /scratch/$id/out.txt`
(Ctrl-C stops only the `tail`, not the job).

While the job runs, the node copies everything in `/scratch/<id>/` that
changed to the results bucket every 2 minutes, except `_inputs/`.

### 5. Results on-prem

```
ls -la /srv/cloud-results/$USER/$id/
cat /srv/cloud-results/$USER/$id/out.txt /srv/cloud-results/$USER/$id/result.txt
```

The login node fetches results from the bucket every 2 minutes, so a file
written on the node shows up here within about 4 minutes, while the job
is still running too. Good: `out.txt` and `result.txt`, owned by you, no
`_inputs`. Your inputs never come back; you still have the originals.

`/srv/cloud-results` is the test location; the final one is not decided
yet.

### 6. The end

```
sacct -j $id -o JobID,State,ExitCode,Elapsed,NodeList
```

Good: `COMPLETED` and `0:0`. The node makes a last copy of
`/scratch/<id>/`, then deletes it, inputs included. The VM is deleted by
Slurm after a few idle minutes. A few minutes later the final files are in
`/srv/cloud-results/$USER/$id/`, and they stay there until you delete
them. In the cloud: the results bucket keeps its copy 30 days; your input
archive stays 7 days after the last job used it, so jobs submitted again
with the same folder don't send it again.

`FAILED` with an exit code other than `0:0` means your script returned an
error: look at `out.txt`. A job that couldn't start for storage reasons
doesn't show up as `FAILED`, it stays held (steps 2 and 3).

### When something goes wrong

| What you see | Means | Do |
|---|---|---|
| `sbatch` fails, message has `stage_in:` | a `#BB_LUA` line is wrong | fix the line as the message says, submit again |
| `PD`, held, reason mentions `not inside`, `leads to`, `contains a link to` | the folder, or a link in it, points outside `/mnt/shared/tmp` | copy the files in, instead of linking them |
| `PD`, held, reason `... limit 100.0G` | folder too big | send less; big shared data goes into the data bucket (`/mnt/shared`, ask the admins) |
| `PD`, held, reason `Permission denied` | you can't read something in your own folder | `chmod`/`chown` it, `scancel`, submit again |
| `PD`, held, reason `inputs changed while being sent` | files changed during the upload | wait for whatever writes them, `scancel`, submit again |
| `PD`, held, other reason (`Vault`, `token`, `403`) | a problem on the admin side | send the admins the job ID |
| `PD` with `BurstBufferStageIn` for a long time | a big folder is uploading, or others' uploads are queued first | wait; `scontrol show job $id` shows if it's still `staging-in` |
| `PD`, held, `launch failed requeued held` | the node couldn't prepare the job (step 3) | send the admins the job ID |
| `R`, but `$HPC_INPUTS/<name>` is old | you edited the folder less than a minute before `sbatch` | wait a minute after editing, submit again |
| no `/srv/cloud-results/$USER/$id/` | not fetched yet (up to 4 min) or output not under `/scratch/<id>/` | wait; check `-o` and `--chdir` in the script |

### For admins: the same job from the inside

The commands, by host, with what good looks like. `1234` stands for the
job ID.

| Step | Where, as | Look at | Good |
|---|---|---|---|
| 1 | controller | `burst_buffer.lua` (`slurm_bb_job_process`), runs inside slurmctld at `sbatch` | only rejects with `stage_in: ...` |
| 2 | controller, root | `grep hpc-bb-stage /var/log/slurm/slurmctld.log \| tail` | `job 1234: 1 input(s) ready: bbdemo` |
| 2 | controller, root | `grep hpc-bb-stage /var/log/auth.log \| tail -n 3` | `slurm` ran `/usr/local/sbin/hpc-bb-stage in 1234 ...` through sudo |
| 2 | controller, root | `/run/hpc-bb-stage/` (token, locks), `/var/lib/hpc-bb-stage/seen/` (last use per archive) | |
| 2 | controller, root | `sudo hpc-bb-stage check` | `check OK: wrote, read and deleted ...` (also refreshes the token) |
| 2 | controller, root | `sudo bash -c 'RCLONE_CONFIG=/dev/null RCLONE_GCS_BUCKET_POLICY_ONLY=true RCLONE_GCS_ACCESS_TOKEN=$(jq -r .token /run/hpc-bb-stage/token.json) rclone lsl :gcs:bmd-hpc-inputs'` | `<user>/<fingerprint>.tar.zst` and `_jobs/1234.json` |
| 3 | node, root | `journalctl -t hpc-prolog \| tail` | `1234: input bbdemo unpacked from gs://bmd-hpc-inputs/<user>/<fingerprint>.tar.zst` |
| 3 | node, root | `cat /var/lib/hpc-scratch-sync/1234.json` | the job is registered for the copy |
| 4 | node, root | `systemctl list-timers hpc-scratch-sync.timer`, `journalctl -u hpc-scratch-sync \| tail` | runs every 2 min, no errors |
| 4 | node, root | `gcloud storage ls -l gs://bmd-hpc-results/<user>/1234/` | the job's files, no `_inputs/` |
| 5 | login node, root | `journalctl -u hpc-results-pull \| tail` | `pulled ...`, not `failed at step: ...` |
| 6 | node, root | `journalctl -t hpc-epilog \| tail` | last copy, `/scratch/1234` deleted |
| 6 | controller, root | `journalctl -u hpc-bb-stage-cleanup \| tail` | the job's manifest removed once it left `squeue` (and is over 1 h old) |

Inputs bucket layout:

```
gs://bmd-hpc-inputs/
├── <user>/<fingerprint>.tar.zst    one per folder version, shared by all jobs using it
└── _jobs/<id>.json                 per job: user, uid, name → archive
```

The Prolog failing drains the node (`sinfo -R` shows the reason); the job
is requeued and held. After fixing: `scontrol update nodename=<node>
state=resume`, then `scontrol release <id>`.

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
