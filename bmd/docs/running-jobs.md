# Running jobs in the cloud

How to run Slurm jobs on the cloud partitions (`gcp-...`), get your input
files to them and your results back, and what to look at when something
doesn't work. The first part is for users; "For admins" at the end
describes how it is built.

> **Status: pilot in progress.** The pilot runs in europe-west4 on
> `gcp-euw4-8c32rspot` (CPU image), europe-west1 (`gcp-euw1-8c32rspot`)
> for the bucket copy. Working and tested: read-only data in both regions
> (buckets `bmd-hpc-data-europe-west4`, main, filled by hand, and
> `-europe-west1`, copied by bmd-ansible `hpc_data_sync`); job output end to
> end on the node (Prolog, 2-minute copy, requeue restore, Epilog); the
> pull to on-prem (bmd-ansible `hpc_results_pull`), moved on 2026-12-03 from
> a test folder on the login node to `/mnt/shared/cloud_results`; the
> `cli_filter` (sets or checks cloud jobs' `--chdir`, `-o`, `-e`,
> `--open-mode` at `sbatch`; tested 2026-12-03, job 694 and after: defaults
> reach the job, wrong `-o` and mixed partitions refused, on-prem untouched);
> a job's own
> results folder (`#BB_LUA results`, 2026-12-03: copied to a new folder,
> an unusable folder reported in `NOT-COPIED.txt`, a wrong line refused at
> `sbatch`); publishing from on-prem NFS into the data buckets (one live
> `data/` copy instead of versions, 2026-12-04: published from `hq-gpu-00`
> via Semaphore, copied to `europe-west1`, mounted by nodes from the new
> images in both regions).
> Job inputs
> (`#BB_LUA stage_in`): working end to end (jobs 368, 369), arrays (20
> tasks), 4 uploads at once, 5 GB inputs, one shared read-only copy per
> node (8-task array, 2026-12-02: 4 tasks starting in the same second on
> one node, one unpack, three reuses), requeue with inputs (job 621,
> 2026-12-03: second run went on after step 14 of 30, log and inputs
> back), a lost VM (job 622, 2026-12-03, VM deleted mid-job: Slurm noticed
> after ~5.5 min, the job went on on another node after the last step the
> dead VM wrote), the hourly inputs cleanup (2026-12-03: 8 manifests of
> finished jobs removed, archives kept). Jobs that run on-prem or in the
> cloud (2026-12-04: job 750 on-prem with inputs, job 759 sent to the cloud
> with on-prem full, results in the same folder, job 762 requeued on-prem
> and resumed after step 11); a private `/tmp` per job.
> Paths marked *TBD* are still open.

Diagram: [running-jobs.drawio](running-jobs.drawio) (open in draw.io).

Cloud nodes can't see on-prem storage, and a spot VM's disk is gone when it
is preempted. Data reaches cloud jobs and comes back three ways:

| What | Path | Direction |
|---|---|---|
| **Shared reference data** (datasets, DBs, models) | data bucket per region, mounted read-only on `/mnt/shared` on every cloud node; one copy of the on-prem shares, published from NFS by admins (Semaphore) | on-prem → cloud, by admins |
| **A job's own inputs** | `#BB_LUA stage_in` in the job script: the controller sends the folder to the inputs bucket while the job is pending, the node unpacks it into `/scratch/<jobid>/_inputs/` (below) | on-prem → cloud, per job, by the user |
| **Outputs** | `/scratch/<jobid>/` → results bucket (every 2 min, at the end, at preemption) → login node pulls into `/mnt/shared/cloud_results/<user>/<jobid>/` | cloud → on-prem, automatic |

## For users

- **Work in `/scratch/$SLURM_JOB_ID`.** It exists on every node of the job
  from the start, is yours (0700), and is the only place that comes back.
  Anything written to `/tmp`, `$HOME` or elsewhere on a cloud node is lost
  when the node goes.
- **Start there.** The folder you submit from (an on-prem path) doesn't
  exist on cloud nodes. For a job on a cloud partition, `sbatch` takes care
  of it (the `cli_filter`, below): whatever you don't set, it sets to

  ```
  #SBATCH --chdir=/scratch                  # start in /scratch, which every cloud node has
  #SBATCH -o /scratch/%j/slurm-%j.out       # the log in the job's folder (arrays: slurm-%A_%a.out)
  #SBATCH --open-mode=append                # a requeued job adds to its log instead of emptying it
  ```

  and says so in one line:

  ```
  sbatch: lua: cloud job: set --chdir=/scratch -o /scratch/%j/slurm-%j.out --open-mode=append; ...
  ```

  Your script then only needs `cd "/scratch/$SLURM_JOB_ID"` first. Writing
  the lines yourself is fine too; then nothing is said.
- **What `sbatch` refuses** for a cloud job, before anything runs (no job
  is created, the message says what to change):
  - `-o` or `-e` anywhere but `/scratch/%j/...` (or `/dev/null`): the log
    would never come back, or the job would fail at start without any log;
  - on-prem and cloud partitions in one `-p` (e.g.
    `-p hq2080tig11r,gcp-euw4-8c32rspot`): Slurm runs a job in one of them,
    and a cloud job's paths don't work on-prem. Submit to one kind only.

  On-prem jobs, `srun` and `salloc` are never changed or refused by this.

  Interactively: `srun --chdir="/scratch/$SLURM_JOB_ID" ...` from the
  `salloc` shell, and `--chdir=/scratch` on any `srun --jobid ... --overlap`.
- **`/tmp` is the job's own, and thrown away at the end** (on-prem and
  cloud nodes): each job sees an empty, private `/tmp` (and `/dev/shm`) on
  the node's local disk, fast, invisible to other jobs, deleted when the
  job ends. Use it for temporary files (`--tmp /tmp`, `$TMPDIR`); copy
  what you want to keep to `/scratch/$SLURM_JOB_ID` (cloud) or your NFS
  folder (on-prem) before the job ends.
- **Keep the log of every run:** a requeued job starts again with the same
  output file. Slurm's default (`--open-mode=truncate`) empties it at
  start, so the first run's lines, restored from the bucket, would be lost;
  with `--open-mode=append` (set for you, above) the second run's lines go
  after them. For a job that runs once, the two are the same.
  Between the runs the log shows two lines that look worse than they are:
  ```
  error: *** JOB 621 ON gcp-8c32rspoteuw4-0 CANCELLED AT ... DUE TO JOB REQUEUE ***
  error: *** REASON: burst_buffer/lua: Stage-out in progress ***
  ```
  That's normal for a requeue: the job starts again by itself (after about
  2 minutes) and continues from its last copied files. The "stage-out"
  reason is Slurm's wording; nothing is staged out.
  After a **spot preemption** there is no such line: the VM is gone before
  anything can be written, so the log goes straight from the first run's
  last line to the next run's first. Meanwhile `squeue` still shows the job
  `R` on the lost node for about 5 minutes, until Slurm notices; then it
  starts again on another node, usually 3-4 minutes later.
- **`/mnt/shared` is read-only** on cloud nodes and has no `tmp`: it is
  a copy of the on-prem `datasets`, `db` and `models`, as of the last
  publish (usually within a couple of weeks; admins publish after
  changes), not the on-prem share itself. Big files read fast
  from it; indexes, databases and many small files don't: copy or unpack
  those to `/scratch/$SLURM_JOB_ID` first ("Reading shared data" below).
- **Inputs:** `#BB_LUA stage_in` lines (below) put them in
  `/scratch/$SLURM_JOB_ID/_inputs/<name>/`, **read-only**, never copied
  back. Anything else you put into `/scratch/<jobid>/` makes the
  round trip back like output; delete big copies in the job when done.
- **Checkpoints:** write to a temporary name and rename when complete; a
  file half-written at copy time is copied half-written. After a requeue
  the job finds its last copied files in `/scratch/$SLURM_JOB_ID` again.
- **Live logs** of a running job, from the login node:
  `srun --jobid <id> --overlap --chdir=/scratch tail -f /scratch/<id>/slurm-<id>.out`
  (an extra step inside the job, on its node; Ctrl-C ends only the `tail`).
  The pulled copy on-prem follows with `tail -F` (capital F: the file is
  replaced, not appended), in chunks every 2-4 minutes.
- **Results** appear in `/mnt/shared/cloud_results/$USER/<jobid>/` on-prem
  within a few minutes, also while the job runs: on the login node and the
  on-prem compute nodes. Only you can open your folder; others see its
  name in `/mnt/shared/cloud_results`, nothing inside.
  They are kept there; the bucket copy is deleted after 30 days. To send
  them somewhere else, see the next section.

## Where results go: `#BB_LUA results`

Without anything in the script, a cloud job's results go to
`/mnt/shared/cloud_results/$USER/<jobid>/` (above). To send one job's
results to a folder of your choice instead, for example the project's,
add one line to the job script:

```
#!/bin/bash -l
#SBATCH -p gcp-euw4-8c32rspot
#SBATCH --chdir=/scratch
#SBATCH -o /scratch/%j/slurm-%j.out
#BB_LUA results /mnt/shared/projects/RAD-2057_1d_optimization/runs
cd "/scratch/$SLURM_JOB_ID"
my-tool --out result.csv
```

Everything the job writes in `/scratch/$SLURM_JOB_ID/` (its log included)
then appears in
`/mnt/shared/projects/RAD-2057_1d_optimization/runs/<jobid>/`, every few
minutes while it runs and once more at the end, **instead of** in
`cloud_results`. Each job gets its own `<jobid>/` folder, so several
jobs, also of different people, can share one folder.

| | |
|---|---|
| Allowed folders | anything under `/mnt/shared/tmp` or `/mnt/shared/projects`, that is also **mounted on the login node** (`tmp`, and the projects mounted there; ask the admins for another project) |
| Missing folders | created for you, as you, like `mkdir -p` |
| Permissions | the copy is written **as you**: it works only where you may write anyway. Folders `rwxr-x---`, files `rw-r-----`, so the folder's group (the project team) can read them, others can't |
| One line per job | at most one `results` line; jobs of an array all go to the same folder, each task in its own `<jobid>/` |
| On-prem jobs | the line is ignored: they write straight to the storage anyway |

A wrong line (relative path, outside those folders, two lines) is refused
at `sbatch` with a message starting `results:`. If the folder can't be
used when the results arrive (not mounted on the login node, no
permission), nothing is copied there and
`/mnt/shared/cloud_results/$USER/<jobid>.NOT-COPIED.txt` says why. The
results stay in the cloud for 30 days, and the copy is tried again every 2
minutes: once you fix the folder, they arrive and the note goes away.

## Jobs that run on-prem or in the cloud

Send a job to an on-prem **and** a cloud partition, and Slurm runs it
on-prem if a node is free, otherwise in the cloud. The **same script**
works on both, because on-prem nodes give such a job the cloud layout:

```
#!/bin/bash -l
#SBATCH -p hq2080tig11r,gcp-euw4-8c32rspot           # on-prem first, the cloud when on-prem is full
#BB_LUA stage_in /mnt/shared/tmp/me/projectA          # inputs → _inputs/projectA/
#BB_LUA results /mnt/shared/projects/RAD-2057/runs    # optional; default cloud_results/me/
cd "/scratch/$SLURM_JOB_ID"
my-tool --input _inputs/projectA/x.pdb --tmp /tmp --out result.csv
```

`sbatch` says `cloud job: runs on-prem if a node is free, otherwise in the
cloud; the same /scratch/$SLURM_JOB_ID layout on both`, and sets
`--chdir=/scratch`, `-o /scratch/%j/slurm-%j.out` and `--open-mode=append`
for you, as for cloud jobs.

| | On-prem node | Cloud node |
|---|---|---|
| your job works in | `/scratch/<jobid>/`, the node's local disk | `/scratch/<jobid>/`, the node's local disk |
| inputs (`_inputs/<name>/`) | copied from the NFS folder when the job starts, read-only, once per node | sent while the job is pending, read-only, once per node |
| results | copied to the results folder every 2 min and at the end | copied home every 2 min and at the end |
| results appear in | `cloud_results/<you>/<jobid>/` or your `results` folder, within ~2 min | the same folder, within ~4 min |
| `/tmp` | private, local, deleted at the end | private, local, deleted at the end |
| `/mnt/shared/{datasets,db,models}` | the on-prem shares (live) | the published copy (as of the last publish) |

- **Ask for what both sides have,** or Slurm can use only one: e.g.
  `--gres=gpu:1` without a GPU type, CPUs and memory that fit both node
  types (`sinfo -o "%P %c %m %G"` shows them).
- **Several nodes** (`-N 2`): the first node's files go to
  `<results>/<jobid>/`, every other node's to
  `<results>/<jobid>/_nodes/<node>/`, on both sides.
- **Inputs are read when the job starts** (on-prem) or while it's pending
  (cloud): don't change the folder until the job runs.
- **After a requeue** (node failure, preemption, `scontrol requeue`) a job
  may continue **on the other side**:
  - same side, or cloud → on-prem: it continues from its earlier files
    (cloud → on-prem: up to ~4 minutes behind);
  - **on-prem → cloud: it starts over.** The cloud can't see what the
    on-prem run wrote. Those files stay in the results folder, but files
    the new run writes with the same name, **the log included**, replace
    them.
  - **Jobs that resume from checkpoints should therefore go to one side
    only** (`-p` with only on-prem or only cloud partitions).
- Jobs with **only** on-prem partitions are not affected by any of this:
  they work on NFS as always. For fast temporary space they can use the
  private `/tmp` and copy their results out at the end.

## Job inputs: `#BB_LUA stage_in`

One line per input folder in the job script; Slurm sends them before the
job starts, and the job finds them in `/scratch/$SLURM_JOB_ID/_inputs/`:

```
#!/bin/bash -l
#SBATCH -p gcp-euw4-8c32rspot
#SBATCH --chdir=/scratch
#SBATCH -o /scratch/%j/slurm-%j.out
#BB_LUA stage_in /mnt/shared/tmp/me/projectA            # → _inputs/projectA/
#BB_LUA stage_in /mnt/shared/tmp/me/params  p2          # second word: its name there → _inputs/p2/
cd "/scratch/$SLURM_JOB_ID"
my-tool _inputs/projectA/input.pdb --params _inputs/p2/run.yaml
```

**Inputs are read-only.** All your jobs on a node that use the same
version of a folder share one copy of it, so no job may change it. If your
tool writes next to its input, copy that file into the job's folder first:

```
cp _inputs/projectA/input.pdb .        # now ./input.pdb is yours to change
my-tool input.pdb
```

Write your results anywhere else in `/scratch/$SLURM_JOB_ID/`, as before.

### Job arrays

The same lines and the same path work in job arrays: every task has its
own `$SLURM_JOB_ID` and finds the inputs in
`/scratch/$SLURM_JOB_ID/_inputs/<name>/`. (There is no variable like
`$HPC_INPUTS` for it: Slurm would set one only for the job you submitted,
not for array tasks.)

| | What happens |
|---|---|
| Sending | Slurm sends inputs for up to about 10 tasks at a time, in the background. The folder is uploaded once; every other task finds it already there (seconds) |
| **When the folder is read** | when **each task** is sent, not at `sbatch`. A 1000-task array is sent over a long time: **don't change the input folder until every task has started** (`squeue -r -u $USER -t PD` shows none left with `BurstBufferStageIn`), or later tasks get the new version |
| On the node | the first task on a node downloads and unpacks the inputs; the others on that node (4 one-CPU tasks on an 8-vCPU node) use the same copy, with no download and no extra disk |
| Disk | one copy per input version per node, not per task. 4 tasks with 10 GB of inputs need 10 GB, not 40 |

- **What happens:** while the job is pending (reason `BurstBufferStageIn`),
  the controller packs each folder as you (`tar`, with your rights),
  compresses it (`zstd`) and uploads it to `gs://bmd-hpc-inputs` as one
  archive. When the node starts, the Prolog unpacks it, again as you, once
  per node: every job on that node using the same version gets it as
  `/scratch/<jobid>/_inputs/<name>/` (a link to the node's one read-only
  copy). A requeued job gets them again.
- **Sent once per version:** an unchanged folder is found in the bucket and
  not sent again, also by 1000 jobs at once. Any change to the folder
  means the whole folder is sent again (one archive, no partial updates).
- **Wait a minute after editing** inputs before `sbatch`: the controller
  may see the old files for up to a minute (NFS caching) and send the old
  version without complaint.
- **Limits, on purpose:**
  - **30 GB per folder** before compression. A CPU node has about 46 GB of
    free disk for inputs and output together (inputs counted once per node,
    however many jobs use them), and moving large
    data sets to the cloud is not supported. Large
    reference data belongs in the data bucket (`/mnt/shared`, ask the
    admins).
  - Only folders under **`/mnt/shared/tmp`**; links are followed, but must
    stay inside it. At most **10** lines per job.
  - **Speed:** one upload runs at about 22 MiB/s (~80 GB an hour), day
    or night. What's sent is compressed: text (PDB, CSV) shrinks 2–5×,
    already compressed data (`.gz`, images, model weights) doesn't. So
    10 GB of text takes about 3 minutes, 10 GB that doesn't compress about
    8, 30 GB about 25. Up to 4 uploads (from different folders or users)
    run at once, each a little slower then; a fifth waits for one to
    finish. On the node, unpacking adds about 1 minute per 10 GB before
    the job starts. Measured: [../tests/inputs-speed.md](../tests/inputs-speed.md).
  - Jobs only on on-prem partitions send nothing; the lines are ignored.
- **Errors:** a bad line rejects the job at `sbatch` with the reason. A
  failed send holds the job with the reason in `squeue` / `scontrol show
  job` (e.g. `projectA: ... is 40.0G, limit 30.0G`); fix it, `scancel`,
  submit again. If the node can't unpack the inputs (or has no room for
  them next to the jobs already running there), the job is requeued and
  held, and the node is drained for the admins to look at.
- **Who sees what:** your folder is read only by your own processes;
  archives are under your name in the bucket, and only your job's node
  unpacks them, as you. Root on the controller and on cloud nodes could
  read them, as root can read your files anywhere.

## Reading shared data (`/mnt/shared`)

`/mnt/shared` on a cloud node is the data bucket of that node's region:
datasets, databases and models the admins published, read-only, at the
same paths as on-prem (`/mnt/shared/datasets/...`). There is no
`/mnt/shared/tmp` on cloud nodes; your own inputs come with
`#BB_LUA stage_in` (above).

How fast it is depends on how you read. Behind it is Google's object
storage: every file opened and every read that isn't cached is a request
of about 40-50 ms. Big files stream fast (about 220 MB/s per reader,
1.5 GB/s per node with 8 readers), and every node gets that speed no
matter how many run at once. Small files and random reads are slow
(about 25-40 files or 20 random reads per second per reader). Measured
numbers, and a comparison with Filestore: [../tests/read-speed.md](../tests/read-speed.md).

- **Big files** (FASTA, models, archives): read them directly from
  `/mnt/shared`, from as many nodes as needed.
- **Random-access data** (indexes, databases): copy to
  `/scratch/$SLURM_JOB_ID` first, then use it there. The copy is
  sequential and fast (200+ MB/s, about 1 GB/s with several copies at
  once); after that, reads are local disk speed. The node's disk limits the
  size.
- **Many small files:** have them in `/mnt/shared` as one archive (ask
  the admins) and unpack it to `/scratch/$SLURM_JOB_ID`, or read them in
  parallel (`xargs -P16`). Your own small files are best sent with
  `#BB_LUA stage_in`: they arrive unpacked on the node's local disk.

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

login node                                                        results appear in /mnt/shared/cloud_results/<you>/<id>/
                                                                  (also while the job still runs)
```

`squeue` shows the job's state in the `ST` column. The ones you'll see on
cloud partitions:

| `ST` | Means | Typical time |
|---|---|---|
| `PD` (pending) | waiting: for its inputs to be sent, or for a free node | inputs: seconds if unchanged since the last job, else the compressed size ÷ about 22 MiB/s (~80 GB an hour) |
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
cat "_inputs/bbdemo/hello.txt"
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
it as one archive, at about 22 MiB/s. Up to 4 uploads run at once for the
whole cluster; if 4 others are uploading, yours waits for a free slot.

`BurstBufferState` then moves on by itself: `staged-in` (inputs are in the
cloud) → `pre-run` (a node is being started) → `running` → `post-run` →
`teardown` → `complete`. Only `staging-in` does real work; the rest are
Slurm's bookkeeping.

If it goes wrong, the job stays `PENDING` but is **held**, and `Reason`
carries our message, e.g. `.../bbdemo is 40.0G, limit 30.0G` or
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
- downloads your input archive and unpacks it, as you, read-only, into
  the node's input area (`/scratch/.inputs/`), unless an earlier job of
  yours on this node already did; then links it as
  `/scratch/<id>/_inputs/bbdemo/`. Your script, started in
  `/scratch/<id>` (the `cd` above), reads it as `_inputs/bbdemo/...`.

If this fails, the job goes back to `PD`, held, with reason
`launch failed requeued held`, and the node is taken out of use for the
admins to look at. That's not something you can fix; send the admins the
job ID.

### 4. The job runs

```
squeue -j $id                      # ST is R, NODELIST shows the node, e.g. gcp-8c32rspoteuw4-0
srun --jobid $id --overlap --chdir=/scratch ls -la /scratch/$id /scratch/$id/_inputs/bbdemo/
srun --jobid $id --overlap --chdir=/scratch cat /scratch/$id/out.txt
```

`srun --jobid $id --overlap` runs one command inside your running job, on
its node, and prints the result on the login node. That's how you look
into `/scratch` on a cloud node: you can't `ssh` there. Good:

```
/scratch/1234:
drwx------ ... you  ... .
drwxr-xr-x ... you  ... _inputs
-rw-r--r-- ... you  ... out.txt
-rw-r--r-- ... you  ... result.txt
/scratch/1234/_inputs/bbdemo/:
dr-x------ ... you  ... .
-r--r--r-- ... you  ... hello.txt
```

(`r-x`, `r--`: no `w`, the inputs are read-only.)

and `out.txt` contains `hello from on-prem`. To follow the output live:
`srun --jobid $id --overlap --chdir=/scratch tail -f /scratch/$id/out.txt`
(Ctrl-C stops only the `tail`, not the job).

While the job runs, the node copies everything in `/scratch/<id>/` that
changed to the results bucket every 2 minutes, except `_inputs/`.

### 5. Results on-prem

```
ls -la /mnt/shared/cloud_results/$USER/$id/
cat /mnt/shared/cloud_results/$USER/$id/out.txt /mnt/shared/cloud_results/$USER/$id/result.txt
```

The login node fetches results from the bucket every 2 minutes, so a file
written on the node shows up here within about 4 minutes, while the job
is still running too. Good: `out.txt` and `result.txt`, owned by you, no
`_inputs`. Your inputs never come back; you still have the originals.

`/mnt/shared/cloud_results` is a share on the storage server, mounted on
the login node and the on-prem compute nodes. Your folder in it is yours
only (0700): the others see that it exists, not what's in it.

### 6. The end

```
sacct -j $id -o JobID,State,ExitCode,Elapsed,NodeList
```

Good: `COMPLETED` and `0:0`. The node makes a last copy of
`/scratch/<id>/`, then deletes it, inputs included. The VM is deleted by
Slurm after a few idle minutes. A few minutes later the final files are in
`/mnt/shared/cloud_results/$USER/$id/`, and they stay there until you delete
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
| `PD`, held, reason `... limit 30.0G` | folder too big | send less; big shared data goes into the data bucket (`/mnt/shared`, ask the admins) |
| `PD`, held, reason `Permission denied` | you can't read something in your own folder | `chmod`/`chown` it, `scancel`, submit again |
| `PD`, held, reason `inputs changed while being sent` | files changed during the upload | wait for whatever writes them, `scancel`, submit again |
| `PD`, held, other reason (`Vault`, `token`, `403`) | a problem on the admin side | send the admins the job ID |
| `PD` with `BurstBufferStageIn` for a long time | a big folder is uploading, or others' uploads are queued first | wait; `scontrol show job $id` shows if it's still `staging-in` |
| `PD`, held, `launch failed requeued held` | the node couldn't prepare the job (step 3) | send the admins the job ID |
| job fails with `Permission denied` or `Read-only file system` on a file in `_inputs/` | inputs are read-only | copy that file into the job's folder first (`cp _inputs/x/file .`) and use the copy |
| `R`, but `_inputs/<name>` is old | you edited the folder less than a minute before `sbatch` | wait a minute after editing, submit again |
| no `/mnt/shared/cloud_results/$USER/$id/` | not fetched yet (up to 4 min), output not under `/scratch/<id>/`, or the job has a `#BB_LUA results` line (then they are in that folder) | wait; check `-o`, `--chdir` and `#BB_LUA results` in the script |
| `sbatch` fails, message starts `cloud job: -o ...` or `-e ...` | the log file isn't under `/scratch/%j/` | use `-o /scratch/%j/<name>`, or leave `-o` out |
| `sbatch` fails, message has `mixes on-prem and cloud partitions` | `-p` lists both kinds | submit to cloud partitions only, or on-prem only |
| `sbatch` fails, message starts `results:` | the `#BB_LUA results` line is wrong | fix it as the message says, submit again |
| `/mnt/shared/cloud_results/$USER/$id.NOT-COPIED.txt` | the job's `results` folder can't be used: the file says why | fix the folder (permissions, or ask the admins to mount the project on the login node); the next copy goes through |

## For admins: how it works

Everything below is for the people running the cluster: how each path is
built, where it logs, and why it was built this way. Roles in bmd-ansible:
`hpc_inputs_stage` (controller, job inputs), `hpc_cloud_storage_install`
(cloud nodes: data mount, Prolog/Epilog, copy to the results bucket),
`hpc_results_pull` (login node), `hpc_data_publish` (operator and an
on-prem compute node, uploads the on-prem data to the main data bucket),
`hpc_data_sync` (operator, copies the data bucket to other regions).

### Read-only data

```
Semaphore "Publish data to cloud" (bmd-ansible playbook hpc_data_publish_playbook.yml, role hpc_data_publish)
  1. warns about cloud nodes that are up (sinfo); picks an idle on-prem upload node (today hq-gpu-00)
  2. upload node: /mnt/shared/<folder> ──gcloud storage rsync──► gs://bmd-hpc-data-europe-west4/data/<folder>/
                  (all of datasets, db, models, or chosen folders, e.g. datasets/proteinX)
playbook hpc_data_sync_playbook.yml (run after a publish; role hpc_data_sync)
  3. operator:    gs://bmd-hpc-data-europe-west4/data/ ──rsync inside Google──► gs://bmd-hpc-data-<region>/data/ (every other region)
cloud node:   gs://bmd-hpc-data-<its region>/data/ ──gcsfuse, read-only, mounted by root at boot──► /mnt/shared
```

**One live copy, no versions** (until 2026-12-03: `vNNNN/` folders with
`_READY`; dropped because the data changes a few times a month and can be
published at quiet times). Each run copies **only what changed**, compared
by size and modification time, and **deletes in the cloud what was deleted
on-prem** (inside the published folder only). The upload uses the
`hpc-data-sync` account with a fresh 1-hour token from Vault per folder;
the operator sends it to the upload node over SSH on stdin, where it stays
in memory, readable only by the account that reads the shares (`bmd`), for
the upload. A run cut off by a token's hour is
finished by the next one. The copy to the other regions (`hpc_data_sync`)
works the same way between buckets, inside Google.

**Cloud nodes that are up during a publish or copy:** a warning, not a
stop. A node caches the data's file list for its whole life (fast
`ls`/`stat`; each request to the bucket costs 40-50 ms), so it keeps the
view it had at boot: it doesn't see new files, and its jobs may get read
errors on files that are changed or deleted meanwhile. Adding files is
harmless. New nodes see the new data, and nodes are deleted a few minutes
after their last job. Both playbooks list the nodes that were up
(`WARNING: cloud nodes are up: ...`).

**Safety:** a share that isn't mounted, or a folder that's missing, empty or
unreadable, on the upload node is refused (it would delete its cloud copy).
Links are never followed. The shares are read as `bmd` (root is squashed on
the storage server and may not read them). Everything published is readable
by every cloud job, so data only some people may see doesn't belong in
these shares.
A dry run (`-e hpc_data_publish_dry_run=true`) shows what would be
uploaded and deleted.

Each region has its own copy with the same layout inside:

```
gs://bmd-hpc-data-<region>/data/{datasets,db,models}/...
```

Nodes don't derive the bucket from their region: the blueprint passes it
as node metadata (`hpc-data-bucket`, from `vars.data_bucket_<region>` via
`node_metadata_<region>`, per nodeset), and the
mount reads that. The region in the name is only for people.

At boot the node mounts the bucket's `data/` folder on `/mnt/shared`,
read-only for everyone: `gs://<bucket>/data/datasets/x` is
`/mnt/shared/datasets/x`. The paths match the on-prem NFS shares
(`/mnt/shared/{datasets,db,models}`), but on cloud nodes all of
`/mnt/shared` is read-only and there is no `/mnt/shared/tmp`: jobs write to
`/scratch/<jobid>`.
New data reaches only nodes that boot after it is published. slurmd
starts only after the mount: if it fails, the node never registers, the
controller marks it down after `ResumeTimeout` and the job is requeued;
`journalctl -u hpc-data-mount` on the node says why.

Bucket settings: regional, Standard, uniform access, public access
prevention, hierarchical namespace, no versioning, no soft delete (the data
can be rebuilt from NFS). `hpc-slurm-compute-node` has Storage Object
Viewer on it, nothing more.

Users only see files; no `gs://` in their tools.

### Job output

```
 node (root)                                      bucket gs://bmd-hpc-results/<user>/<jobid>/
 ───────────                                      ──────
 Prolog: create /scratch/<jobid> (user, 0700),
         restore from bucket if requeued    ◄──
 timer, every 2 min                         ──►   copy
 shutdown hook (preemption, ~25 s)          ──►   last copy
 Epilog: final copy, delete local           ──►   (on failure: keep local, timer retries)

 login node (root timer, every 2 min) ◄── pull into /mnt/shared/cloud_results/<user>/<jobid>/   (one way, nothing deleted)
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

**Defaults for users:** a `cli_filter` (Lua, bmd-ansible
`slurmctld_install`, `cli_filter.lua` next to `slurm.conf`, fetched by the
login node like `slurm.conf`) runs inside `sbatch`. For jobs with a cloud
partition (any not in `slurm_partitions`) it sets `--chdir=/scratch`,
`-o /scratch/%j/slurm-%j.out` and `--open-mode=append` when not set, and
refuses `-o`/`-e` outside `/scratch/%j/` and `-p` lists mixing on-prem and
cloud partitions. Without it, a cloud job starts in the submit directory,
which doesn't exist on cloud nodes (Slurm falls back to `/tmp`, whose files
are lost). It runs as the user, so it's a convenience, not a control: the
first check a job meets, which can change its settings or refuse it before
it exists, but a user with their own Slurm client could skip it. What
protects data and the system sits behind it and can't be skipped:
`burst_buffer.lua` inside slurmctld, and the root helpers on the controller,
the nodes and the login node, which do everything with users' files as the
user. Tested 2026-12-03 (job 694 and after).

### Where the `#BB_LUA` lines are handled

The `#BB_LUA` lines are read in three places; none of them runs on a cloud
node:

| What | Where, as | When | Does | Logs |
|---|---|---|---|---|
| `burst_buffer.lua`, `slurm_bb_job_process` | controller, inside slurmctld | at `sbatch` | checks the lines' text only (`stage_in`, `results`); a bad line rejects the job, the user sees the message at once | only the user's `sbatch` error; nothing in a log |
| `burst_buffer.lua`, `slurm_bb_data_in` | controller, a process of slurmctld's (`slurmscriptd`), as `slurm` | while the job is pending (`BurstBufferStageIn`) | cloud jobs only: `sudo -n hpc-bb-stage in <jobid> <uid>`, which sends the `stage_in` folders and writes the job's manifest; it skips `results` lines | `grep hpc-bb-stage /var/log/slurm/slurmctld.log` (one line per job, or the error that holds it); the sudo calls in `/var/log/auth.log`; `journalctl -t burst_buffer.lua` (Slurm's own debug lines) |
| `hpc-bb-stage cleanup` | controller, root, hourly timer | hourly | manifests of finished jobs, archives unused 7 days | `journalctl -u hpc-bb-stage-cleanup` |
| `hpc-results-dests` | login node, root, from the pull | every 2 min | reads the `results` line of each cloud job Slurm knows, once, and notes it in `/var/lib/hpc-results-pull-dests/<jobid>` | in the pull's journal, lines starting `hpc-results-dests:` (only problems) |
| `hpc-results-pull` | login node, root (the copies as the user) | every 2 min | bucket → `cloud_results/<user>/`, or a job's own folder | `journalctl -u hpc-results-pull`: `pulled ...` per run; `<user> job <id>: not copied to ...` when a job's folder can't be used (the user gets `<id>.NOT-COPIED.txt` with the same reason) |

### Following a job from the inside

The commands, by host, with what good looks like. `1234` stands for the
job ID.

| Step | Where, as | Look at | Good |
|---|---|---|---|
| 1 | controller | `burst_buffer.lua` (`slurm_bb_job_process`), runs inside slurmctld at `sbatch` | only rejects with `stage_in: ...` or `results: ...` |
| 2 | controller, root | `grep hpc-bb-stage /var/log/slurm/slurmctld.log \| tail` | `job 1234: 1 input(s) ready: bbdemo` |
| 2 | controller, root | `grep hpc-bb-stage /var/log/auth.log \| tail -n 3` | `slurm` ran `/usr/local/sbin/hpc-bb-stage in 1234 ...` through sudo |
| 2 | controller, root | `/run/hpc-bb-stage/` (token, locks), `/var/lib/hpc-bb-stage/seen/` (last use per archive) | |
| 2 | controller, root | `sudo hpc-bb-stage check` | `check OK: wrote, read and deleted ...` (also refreshes the token) |
| 2 | controller, root | `sudo bash -c 'RCLONE_CONFIG=/dev/null RCLONE_GCS_BUCKET_POLICY_ONLY=true RCLONE_GCS_ACCESS_TOKEN=$(jq -r .token /run/hpc-bb-stage/token.json) rclone lsl :gcs:bmd-hpc-inputs'` | `<user>/<fingerprint>.tar.zst` and `_jobs/1234.json` |
| 3 | node, root | `journalctl -t hpc-prolog \| tail` | `1234: input bbdemo unpacked from gs://bmd-hpc-inputs/<user>/<fingerprint>.tar.zst`, or `... already on this node (<user>-<fingerprint>)` |
| 3 | node, root | `ls -la /scratch/.inputs/`, `cat /var/lib/hpc-scratch-sync/*.inputs` | one copy per input version; which copies the running jobs use |
| 3 | node, root | `cat /var/lib/hpc-scratch-sync/1234.json` | the job is registered for the copy |
| 4 | node, root | `systemctl list-timers hpc-scratch-sync.timer`, `journalctl -u hpc-scratch-sync \| tail` | runs every 2 min, no errors |
| 4 | node, root | `gcloud storage ls -l gs://bmd-hpc-results/<user>/1234/` | the job's files, no `_inputs/` |
| 5 | login node, root | `journalctl -u hpc-results-pull \| tail` | `pulled ...`, not `failed at step: ...`; no `not copied to ...` for the job |
| 5 | login node, root | `cat /var/lib/hpc-results-pull-dests/1234` | `{"user": ..., "folder": ""}` (default) or the job's own folder |
| 6 | node, root | `journalctl -t hpc-epilog \| tail` | last copy, `/scratch/1234` deleted |
| 6 | controller, root | `journalctl -u hpc-bb-stage-cleanup \| tail` | the job's manifest removed once it left `squeue` (and is over 1 h old) |

Inputs bucket layout:

```
gs://bmd-hpc-inputs/
├── <user>/<fingerprint>.tar.zst    one per folder version, shared by all jobs using it
└── _jobs/<id>.json                 per job: user, uid, name → archive
```

The Prolog failing drains the node (`sinfo -R` shows the reason;
`journalctl -t hpc-prolog` on the node the details, e.g. `no room on this
node for ...`); the job is requeued and held. After fixing: `scontrol update nodename=<node>
state=resume`, then `scontrol release <id>`.

#### Who cleans what

| What | Cleaned by | When |
|---|---|---|
| inputs bucket: manifests, archives | controller, `hpc-bb-stage cleanup`, hourly | manifest: job gone from `squeue`, over 1 h old; archive: 7 days unused. Bucket lifecycle 60 days as a backstop |
| `/scratch/<id>` on the node (`_inputs/` holds only links) | Epilog | job end, after the last copy |
| shared input copies, `/scratch/.inputs/` on the node | Prolog of a later job (make room) | only when a new copy doesn't fit: copies no running job uses go first, least recently used first. Otherwise they stay until the node is deleted |
| the node | Slurm (suspend) | idle for a while |
| results bucket | bucket lifecycle | 30 days after last write |
| on-prem results (`/mnt/shared/cloud_results/<user>/`) | only the user | never automatically |
| on-prem input folders (`/mnt/shared/tmp`) | only the user | never; the controller only reads them |

### Who can read what

Users never get Google credentials: the metadata server is blocked for
non-root users by an nftables table of its own (DNS and NTP stay open). Only root on the node copies to and from
buckets. `hpc-slurm-compute-node` has Storage Object User on the results
bucket, so root on any cloud node could read every user's results there;
the same as root on any node reading users' files anyway. The same goes for
the inputs bucket (nodes can read it; the controller's `hpc-inputs-stage`
token, root only, can write it). Users are kept apart by Unix ownership, the same as on-prem.

### Why not ...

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
