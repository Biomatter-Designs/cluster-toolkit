# Tests and measurements

Scripts to measure the cloud partitions, and what they measured. Nothing
here is installed or run automatically; each is run by hand when needed.

| File | What |
|---|---|
| [read-speed.md](read-speed.md) | shared data read speed: data bucket (gcsfuse) vs Filestore, 1 and 10 nodes (2026-12-02) |
| [inputs-speed.md](inputs-speed.md) | job inputs (`#BB_LUA stage_in`): upload speed and why, 4 uploads at once, unpack time on the node, node disk (2026-12-02) |
| `make-perfdata.sh` | makes the ~23 GiB of random test data for the read tests, in a bucket prefix or a folder |
| `perftest.sh` | read test on one node: metadata, random 4K, big files, parallel readers, small files |
| `perftest-n.sh` | the same on N nodes at once, with total and per-node numbers |
| [disk-benchmark.md](disk-benchmark.md) | boot disk speed: pd-balanced vs Hyperdisk at three settings (2026-11-25) |
| `disk_bench.sh` | the fio script behind it |
| [nfs-vs-local.md](nfs-vs-local.md) | on-prem node `hq-gpu-00`: local disk vs NFS (2026-12-04) |
| `nfs-bench.sh` | the script behind it (fio plus a small-file test) |

## Read speed of `/mnt/shared`

**1. Test data.** In Cloud Shell (inside Google, so the ~23 GiB don't
cross the office WAN), into the data bucket's `data/` folder:

```
nohup bash make-perfdata.sh "gs://bmd-hpc-data-europe-west4/data/_perftest" > perfdata.log 2>&1 &
tail -f perfdata.log
```

Ctrl-C ends only the `tail`. If Cloud Shell disconnects, run the first
line again: what's already uploaded is skipped. The node mount is
read-only; the bucket itself is written by you. The publish from NFS
leaves `data/_perftest` alone (it syncs only `data/datasets`, `data/db`,
`data/models`), but copies it to the other regions; delete it by hand
when the tests are done: `gcloud storage rm -r gs://bmd-hpc-data-europe-west4/data/_perftest`.

**2. Fresh nodes.** Nodes cache the bucket's listing for good, so only
nodes started after step 1 see `_perftest/`. Before submitting, every node
of the partition should be powered down (`idle~` in
`sinfo -p gcp-euw4-8c32rspot`).

**3. Run**, on the login node:

```
sbatch perftest.sh                    # 1 node
sbatch -N 10 perftest-n.sh            # 10 nodes
```

Results in `/mnt/shared/cloud_results/$USER/<jobid>/perftest.txt` (or
`perftest-n.txt`) after the job ends.

**On another cluster:** make the data with
`bash make-perfdata.sh /some/shared/folder`, then pass the folder and that
cluster's partition and output path on the command line (they win over the
`#SBATCH` lines):

```
sbatch -p <partition> --chdir="$HOME" -o "$HOME/perftest-%j.txt" perftest.sh /some/shared/folder
sbatch -N 10 -p <partition> --chdir="$HOME" -o "$HOME/perftest-n-%j.txt" perftest-n.sh /some/shared/folder
```

Check the first lines of the output: `mounted from` must be the share you
meant to test. Run on nodes that haven't read the files before: a node
that has them in RAM reports memory speed, not storage speed.

**4. Clean up:**

```
gcloud storage rm -r "gs://bmd-hpc-data-europe-west4/$V/_perftest"
```

Running nodes still list `_perftest/` until they are recreated; new ones
don't see it.
