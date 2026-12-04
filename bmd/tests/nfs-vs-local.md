# On-prem node: local disk vs NFS

Measured 2026-12-04 on `hq-gpu-00` with `nfs-bench.sh` (fio, plus a
small-file test), as a normal user through Slurm. Local: the node's own
1.8 TB disk (`/var/tmp`). NFS: `/mnt/shared/tmp` on the storage server
(192.168.200.8) over the node's 10G storage link.

| Test | Local disk | NFS | Local is |
|---|---|---|---|
| Random read 4K, IOPS | 634,000 | 148,000 | 4× faster |
| **Random write 4K, IOPS** | **537,000** | **17,700** | **30× faster** |
| Sequential read, MiB/s | 1,512 | 1,159 | 1.3× |
| Sequential write, MiB/s | 2,800 | 1,171 | 2.4× |
| Single request (4K, one at a time) | 71 µs | 196 µs | 2.8× |
| 5,000 small files: create | 8.9 s | 17.0 s | 2× |
| … stat | 9.0 s | 10.8 s | ~1.2× |
| … read all | 0.21 s | 1.94 s | 9× |
| **… delete** | **0.06 s** | **2.5 s** | **45×** |

The small-file create and stat times are mostly the test starting one
small program per file (about 1.8 ms each, on both sides); the real cost of
NFS there is the extra ~1.6 ms per file created.

In short:
- **Big files are fine on NFS:** about 1.15 GB/s each way, which is the 10G
  link itself. Results, datasets and large outputs lose little.
- **Small random writes and many-file work are where NFS loses:** 30× for
  random writes, 45× for deleting, 9× for reading many small files.
  Typical cases: temporary databases (SQLite), tools that write thousands of
  intermediate files, conda/pip installs.
- **Every request costs about 0.2 ms instead of 0.07 ms;** chatty tools feel
  it.
- **NFS is shared:** a job hammering it with small writes slows the storage
  server for everyone.

## Raw output

```
=================== /var/tmp/bench-gcerniauskas (local) ===================
/dev/mapper/ubuntu--vg--1-ubuntu--lv  1.8T  211G  1.5T  13% /
rand-read-4k-IOPS   read: IOPS=634k, BW=2476MiB/s   lat avg=403 us, 99th=1631 us
rand-write-4k-IOPS  write: IOPS=537k, BW=2099MiB/s  lat avg=476 us, 99th=2008 us
seq-read-1M-MBps    read: IOPS=1511, BW=1512MiB/s   lat avg=84.6 ms, 99th=89 ms
seq-write-1M-MBps   write: IOPS=2799, BW=2800MiB/s  lat avg=45.7 ms, 99th=52 ms
latency-4k-qd1      read: IOPS=13.6k, BW=53.0MiB/s  lat avg=71 us, 99th=84 us
small files: create 8.913 s, stat 8.957 s, read 0.211 s, delete 0.056 s

=================== /mnt/shared/tmp/gcerniauskas/bench (NFS) ===================
192.168.200.8:/mnt/prod-shared-storage/tmp   21T  249G   21T   2% /mnt/shared/tmp
rand-read-4k-IOPS   read: IOPS=148k, BW=579MiB/s    lat avg=1725 us, 99th=4047 us
rand-write-4k-IOPS  write: IOPS=17.7k, BW=69.0MiB/s lat avg=14.5 ms, 99th=21.1 ms
seq-read-1M-MBps    read: IOPS=1158, BW=1159MiB/s   lat avg=110 ms, 99th=171 ms
seq-write-1M-MBps   write: IOPS=1170, BW=1171MiB/s  lat avg=109 ms, 99th=144 ms
latency-4k-qd1      read: IOPS=5041, BW=19.7MiB/s   lat avg=196 us, 99th=359 us
small files: create 16.986 s, stat 10.790 s, read 1.935 s, delete 2.519 s
```

Repeat: install fio on the node (`sudo apt-get install -y fio`), then the
`srun` line at the top of `nfs-bench.sh`; remove the two test folders
afterwards.
