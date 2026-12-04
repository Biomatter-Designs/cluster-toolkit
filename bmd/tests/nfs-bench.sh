#!/bin/bash
# Local disk vs NFS on the node it runs on: fio + many small files.
# Usage: bash nfs-bench.sh <dir>...   (env: SIZE=4G RUNTIME=30 FILES=5000)
# Run as a job, as a normal user, e.g. on hq-gpu-00:
#   srun -p hq2080tig11r -c 4 --mem=8G bash nfs-bench.sh /var/tmp/bench-$USER /mnt/shared/tmp/$USER/bench
# Needs fio on the node. Results so far: nfs-vs-local.md.
set -euo pipefail
SIZE=${SIZE:-4G}; RUNTIME=${RUNTIME:-30}; FILES=${FILES:-5000}
TIMEFORMAT='%R s'
run() { # name file rw bs iodepth numjobs
	echo "--- $1 ---"
	fio --name="$1" --filename="$2" --size="$SIZE" --runtime="$RUNTIME" --time_based \
		--direct=1 --ioengine=libaio --group_reporting \
		--rw="$3" --bs="$4" --iodepth="$5" --numjobs="$6" |
		grep -E "^\s*(read|write):|^\s+lat \(|99.00th" || true
}
echo "node: $(hostname)"
for dir in "$@"; do
	mkdir -p "$dir"
	f="$dir/fio.testfile"
	echo; echo "=================== $dir ==================="
	df -h "$dir" | tail -1
	fio --name=prefill --filename="$f" --size="$SIZE" --rw=write --bs=1M --iodepth=32 --direct=1 --ioengine=libaio >/dev/null
	run "rand-read-4k-IOPS"  "$f" randread  4k 64 4
	run "rand-write-4k-IOPS" "$f" randwrite 4k 64 4
	run "seq-read-1M-MBps"   "$f" read      1M 32 4
	run "seq-write-1M-MBps"  "$f" write     1M 32 4
	run "latency-4k-qd1"     "$f" randread  4k 1  1
	rm -f "$f"
	d="$dir/smallfiles"; mkdir -p "$d"
	echo "--- small files: $FILES x 4 KiB (create, stat, read, delete) ---"
	time (for i in $(seq "$FILES"); do head -c 4096 /dev/zero > "$d/f$i"; done)
	time (for i in $(seq "$FILES"); do stat -c %s "$d/f$i" >/dev/null; done)
	time (cat "$d"/f* >/dev/null)
	time (rm -rf "$d")
done
