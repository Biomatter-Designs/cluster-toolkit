# Job inputs: upload and unpack speed

How fast `#BB_LUA stage_in` gets a job's input folder to the cloud: the
controller's upload to the inputs bucket, and the node's download and
unpack before the job starts. Measured 2026-12-02. The decisions it led to
are in bmd-ansible `roles/hpc_inputs_stage` (4 upload slots of 24 MiB/s,
30 GiB per folder); what users are told is in
[running-jobs.md](../docs/running-jobs.md), "Job inputs".

## Setup

- Controller `hq-virt-slurm-ctrl` (on-prem), reading the folder over NFS
  (`/mnt/shared/tmp`, read-only), `tar | zstd -3 | rclone rcat` to
  `gs://bmd-hpc-inputs` (europe-west4), rclone 1.75.2, 1 Gbit/s office WAN.
- Node: `gcp-euw4-8c32rspot` (n2-standard-8, 64 GB pd-balanced boot disk).
- Test folders: one 5 GiB file of random data (doesn't compress) and one of
  CSV-like text (`awk` printing numbers).

## 1. One upload

| Folder | Sent (after zstd) | Time | Speed |
|---|---|---|---|
| 5 GiB random | 5.0 GiB | 3 min 30 s | 24 MiB/s |
| 5 GiB text | 2.0 GiB (2.5× smaller) | 1 min 33 s | 22 MiB/s |
| the same random folder again | nothing | 0.4 s | `already there` |

Half the 47 MiB/s cap that was set then, compression or not: the limit is
in the upload, not in NFS, tar or zstd (17-43 s of CPU in 1.5-3.5 min).

## 2. Why one upload is slow

1 GiB of random data from the controller's disk, each way:

| Upload | Time | Speed |
|---|---|---|
| streamed (`rcat`, as the helper), cap 47M | 49 s | 21 MiB/s |
| streamed, cap 94M | 46 s | 22 MiB/s |
| streamed, no cap | 52 s | 20 MiB/s |
| plain file (`copyto`), no cap | 36 s | 28 MiB/s |
| 4 plain files of 256 MiB at once | 12 s for all | 85 MiB/s together |
| plain file, TCP BBR | 25 s | 41 MiB/s |
| streamed, TCP BBR | 45 s | 23 MiB/s |
| streamed, BBR + no slow start after idle | 44 s | 23 MiB/s |

- **The cap isn't what limits:** with no cap a stream is no faster.
- **The line isn't either:** 4 uploads side by side reach 85 MiB/s.
- **A stream is limited by how Google takes it.** A stream's size is
  unknown up front, so it goes up as a resumable upload, chunk by chunk,
  and rclone waits for Google's answer after each chunk. The line is idle
  during every wait. rclone 1.75 has no chunk size setting for Google
  Cloud Storage (`--gcs-chunk-size`: unknown flag), and `gcloud` streams
  the same way. A plain file goes as one continuous upload.
- **BBR** (TCP congestion control that doesn't slow down on single
  packet losses) makes one plain upload 45% faster, but can't help a
  stream, which is idle half the time. Not used: the controller only
  sends streams.

Options weighed: cutting each archive into pieces uploaded as plain files
in parallel (full speed per upload, but a bigger change to the helper,
the node and cleanup), a longer token, a lower size limit. Chosen: several
uploads at once, each still one stream. The total is set by the number of
uploads, not by a bandwidth timetable.

## 3. Four uploads at once

Five different 2 GiB random folders started within 5 s, 4 upload slots:

| Folder | Done after | |
|---|---|---|
| bbpar1-4 | 130-135 s | side by side: 15.5 MiB/s each, **62 MiB/s (~520 Mbit/s) together** |
| bbpar5 | 247 s | waited for a free slot, then ran alone (~18 MiB/s) |

Each upload gets slower when four run (15.5 instead of 22 MiB/s):
something on the path (office firewall, NAT or other WAN traffic) takes
part. Together they still move about 2.8× what one upload does, within
the 800 Mbit/s (4 × 24M) ceiling.

## 4. Unpacking on the node

A job with the 5 GiB random input, already in the bucket:

```
13:17:19  Prolog starts (slurmd: "prolog for JobId=456 ... ran for 23 seconds")
13:17:42  hpc-prolog: 456: input bb5g-rand unpacked from gs://bmd-hpc-inputs/.../47f0...tar.zst
13:17:42  slurmd: Launching batch JobId=456
```

- **23 s for 5 GiB** (download, `zstd -d`, `tar -x` as the user): about
  230 MB/s, close to the single-reader speed of the data bucket
  ([read-speed.md](read-speed.md)). About 1 minute per 10 GB.
- The file arrived whole (5,368,709,120 bytes), owned by the user, with its
  modes and group as on-prem.

## 5. Disk on a CPU node

```
/dev/root   62G   22G used   41G free     (with the 5 GiB input unpacked)
```

The system takes about 17 GB of the 64 GB boot disk, leaving about 46 GB
for inputs and the job's output together. A 50 GiB input (54 GB) would
not fit: the Prolog would fail, the node drain and the job be held. Hence
the limit of **30 GiB** per folder. Raising it needs bigger boot disks
first (`cpu_disk_size_gb` in the blueprint).

## What this means

| Input (raw) | Text (2.5× zstd), alone | Doesn't compress, alone | Doesn't compress, 4 at once | Unpack on the node |
|---|---|---|---|---|
| 1 GiB | ~20 s | ~45 s | ~1 min | ~5 s |
| 10 GiB | ~3 min | ~8 min | ~11 min | ~45 s |
| 30 GiB (the limit) | ~9 min | ~23 min | ~33 min | ~2-3 min |

All well within the upload token's hour. An unchanged folder is never sent
again (`already there` in under a second), however many jobs use it.

## Repeating it

On the login node, as yourself, make the folders, then wait a minute (the
controller's NFS cache may still show the old state):

```
mkdir -p /mnt/shared/tmp/$USER/bb5g-rand /mnt/shared/tmp/$USER/bb5g-text
head -c 5G /dev/urandom > /mnt/shared/tmp/$USER/bb5g-rand/data.bin
awk 'BEGIN{srand(1); for(i=0;;i++) printf "%d,%.6f,%.6f,%.6f\n", i, rand(), rand(), rand()}' | head -c 5G > /mnt/shared/tmp/$USER/bb5g-text/data.csv
```

On the controller (a folder is sent only once: change it, or make new
ones, to measure again):

```
time sudo hpc-bb-stage stage <user> /mnt/shared/tmp/<user>/bb5g-rand
time sudo hpc-bb-stage stage <user> /mnt/shared/tmp/<user>/bb5g-text
```

Unpacking: a job with `#BB_LUA stage_in /mnt/shared/tmp/<user>/bb5g-rand`,
then on its node `journalctl -t hpc-prolog -o short-precise` and
`journalctl -u slurmd | grep prolog` (also from inside the job:
`srun --jobid <id> --overlap --chdir=/scratch --pty bash -l`, then `sudo`
as an admin).
