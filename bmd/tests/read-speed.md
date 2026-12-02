# Read speed: data bucket vs Filestore

How fast cloud jobs can read shared data: our data bucket on `/mnt/shared`
(gcsfuse), compared with a Filestore share. Scripts: `make-perfdata.sh`,
`perftest.sh`, `perftest-n.sh` in this folder ([README.md](README.md)).
What users are told to do with this: [running-jobs.md, "Reading shared
data"](../docs/running-jobs.md#reading-shared-data-mntshared).

## Setup

Measured 2026-12-02, the same test on both: the data bucket over gcsfuse
on `gcp-euw4-8c32rspot` (n2-standard-8), and for comparison a Filestore
share (Regional tier, europe-west4, 120 MiB/s read and 12,000 read IOPS
provisioned) over NFS 4.1 on n2 nodes of another cluster in the same VPC.
Random test data; on 10 nodes every node reads the same files at the same
time. Per node: slowest-fastest node.

## Results

| Read | Bucket, 1 node | Filestore, 1 node | Bucket, 10 nodes: total (per node) | Filestore, 10 nodes: total (per node) | Better |
|---|---|---|---|---|---|
| one big file, 1 reader, 16 MiB blocks | 226 MB/s | 189 MB/s | **1,918 MB/s** (192-260) | 455 MB/s (46-47) | bucket, 4× at 10 nodes |
| one file, 128 KiB blocks (`cp`, `cat`) | **223 MB/s** | 75 MB/s | **2,147 MB/s** (215-264) | 453 MB/s (45-48) | bucket, 3-5× |
| 8 files, 8 readers per node | **1,458 MB/s** | 517 MB/s | **10,077 MB/s** (1,009-1,583) | 403 MB/s (40-50) | bucket, 3× / 25× |
| small files (100 KiB), 1 reader per node | 26 files/s | **152 files/s** | 386 files/s (39) | **1,188 files/s** (119) | Filestore, 3-6× |
| small files, 16 readers per node | 415 files/s | **1,733 files/s** | **6,137 files/s** (614-628) | 3,031 files/s (303-305) | Filestore on 1 node, bucket on 10 |
| random 4 KiB reads, 1 thread per node | 20/s (49 ms each) | **414/s (2.4 ms)** | 203/s (20-22) | **3,716/s** (374-472) | Filestore, 18-20× |
| `ls -lR` (stat each file) | **2,395 files/s** | 728 files/s | (2,256-2,628) | (722-5,391) | bucket, 3× |

## What the numbers show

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

**Chosen: the bucket.** Its weak spot, small and random reads, has a cheap
way around (below); Filestore's, the fixed total speed, doesn't.

## What follows for jobs

- **Big files:** read directly from `/mnt/shared`, from any number of
  nodes.
- **Random-access data** (indexes, databases): copy to `/scratch` first;
  the copy is sequential and fast, later reads are local.
- **Many small files:** one archive unpacked to `/scratch`, or parallel
  readers; users' own files come unpacked with `#BB_LUA stage_in`.

Not used, kept as an option: gcsfuse's file cache on the local disk
(downloads a file whole on first read, so later random reads are local),
at the cost of scratch disk space. Worth testing if real jobs do random
reads on data too big to copy.

## Raw output

Bucket, 1 node (`perftest.sh`):

```
host gcp-8c32rspoteuw4-1, 8 cpus, 31 GiB RAM, 2026-12-02T10:51:14+02:00
mounted from: bmd-hpc-data-europe-west4 fuse.gcsfuse on /mnt/shared
list big par copy small (10010 files)                    0.5 s    18692 files/s
ls -lR big par copy small (stat each)                    4.2 s     2395 files/s
big/10G.bin: random 4K reads, 1 thread                  24.4 s       20 reads/s (48.9 ms each)
big/10G.bin: 1 reader, 16 MiB blocks                    47.5 s      226 MB/s
copy/4G.bin: 1 reader, 128 KiB blocks                   19.2 s      223 MB/s
par/1G.{1..8}.bin: 8 readers                             5.9 s     1458 MB/s
small/s1 (5000 x 100 KiB): 1 reader                    193.4 s       26 files/s
small/s2 (5000 x 100 KiB): 16 readers                   12.0 s      415 files/s
```

Filestore, 1 node:

```
host bmdslurm-cpu8c-0, 8 cpus, 62 GiB RAM, 2026-12-02T10:38:00+02:00
mounted from: 10.208.208.66:/bmd_shared_drive nfs4 on /mnt/shared
options:      rw,relatime,vers=4.1,rsize=524288,wsize=1048576,namlen=255,hard,proto=tcp,timeo=600,retrans=2,sec=sys,...
list big par copy small (10010 files)                    0.6 s    15457 files/s
ls -lR big par copy small (stat each)                   13.8 s      728 files/s
big/10G.bin: random 4K reads, 1 thread                   1.2 s      414 reads/s (2.4 ms each)
big/10G.bin: 1 reader, 16 MiB blocks                    56.8 s      189 MB/s
copy/4G.bin: 1 reader, 128 KiB blocks                   57.5 s       75 MB/s
par/1G.{1..8}.bin: 8 readers                            16.6 s      517 MB/s
small/s1 (5000 x 100 KiB): 1 reader                     33.0 s      152 files/s
small/s2 (5000 x 100 KiB): 16 readers                    2.9 s     1733 files/s
```

Bucket, 10 nodes (`perftest-n.sh`):

```
10 nodes: gcp-8c32rspoteuw4-[0-9], 8 cpus and 31 GiB RAM each, 2026-12-02T11:08:46+02:00
list big par copy small (10010 files)       0.7 s   all  137292 files/s   per node 13819..18016  (10 nodes)
ls -lR big par copy small (stat each)       4.4 s   all   22520 files/s   per node  2256..2628   (10 nodes)
big/10G.bin: random 4K reads, 1 thread     24.7 s   all     203 reads/s   per node    20..22     (10 nodes)
big/10G.bin: 1 reader, 16 MiB blocks       56.0 s   all    1918 MB/s      per node   192..260    (10 nodes)
copy/4G.bin: 1 reader, 128 KiB blocks      20.0 s   all    2147 MB/s      per node   215..264    (10 nodes)
par/1G.{1..8}.bin: 8 readers                8.5 s   all   10077 MB/s      per node  1009..1583   (10 nodes)
small/s1 (5000 x 100 KiB): 1 reader       129.6 s   all     386 files/s   per node    39..39     (10 nodes)
small/s2 (5000 x 100 KiB): 16 readers       8.1 s   all    6137 files/s   per node   614..628    (10 nodes)
```

Filestore, 10 nodes. "list" and "ls -lR" totals are inflated: the nodes
started those steps at different moments; per node is valid.

```
10 nodes: bmdslurm-cpu8c-[0-9], 8 cpus and 62 GiB RAM each, 2026-12-02T11:04:59+02:00
list big par copy small (10010 files)      12.6 s   all    7938 files/s   per node 11781..35617  (10 nodes)
ls -lR big par copy small (stat each)      13.9 s   all    7219 files/s   per node   722..5391   (10 nodes)
big/10G.bin: random 4K reads, 1 thread      1.3 s   all    3716 reads/s   per node   374..472    (10 nodes)
big/10G.bin: 1 reader, 16 MiB blocks      235.8 s   all     455 MB/s      per node    46..47     (10 nodes)
copy/4G.bin: 1 reader, 128 KiB blocks      94.8 s   all     453 MB/s      per node    45..48     (10 nodes)
par/1G.{1..8}.bin: 8 readers              213.0 s   all     403 MB/s      per node    40..50     (10 nodes)
small/s1 (5000 x 100 KiB): 1 reader        42.1 s   all    1188 files/s   per node   119..119    (10 nodes)
small/s2 (5000 x 100 KiB): 16 readers      16.5 s   all    3031 files/s   per node   303..305    (10 nodes)
```
