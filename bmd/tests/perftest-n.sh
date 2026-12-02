#!/bin/bash
#SBATCH -J perftest-n
#SBATCH -p gcp-euw4-8c32rspot
#SBATCH -N 2
#SBATCH --ntasks-per-node=1
#SBATCH --exclusive
#SBATCH -t 90
#SBATCH --chdir=/scratch
#SBATCH -o /scratch/%j/perftest-n.txt
# The reads of perftest.sh on every node of the job at once (one srun per test,
# so all nodes start each test together). Node count: sbatch -N 10 perftest-n.sh
#   all:      everything read by all nodes / time from first start to last end
#   per node: slowest..fastest node
# Arg: data folder (default /mnt/shared/_perftest).
# Another cluster: sbatch -N 10 -p <partition> --chdir="$HOME" -o "$HOME/perftest-n-%j.txt" perftest-n.sh <folder>
set -u
DATA=${1:-/mnt/shared/_perftest}
G=1073741824
N=$SLURM_JOB_NUM_NODES
SRC=/tmp/perftest-src-$SLURM_JOB_ID.sh
H=/tmp/perftest-one-$SLURM_JOB_ID.sh

[[ -f $DATA/big/10G.bin ]] || { echo "no test data in $DATA"; exit 1; }

# One test on one node; prints "<host> <start> <end>".
cat > "$SRC" <<'EOF'
#!/bin/bash
D=$2
s=$(date +%s.%N)
case $1 in
list) find "$D/big" "$D/par" "$D/copy" "$D/small" -type f > /dev/null ;;
stat) ls -lR "$D/big" "$D/par" "$D/copy" "$D/small" > /dev/null ;;
rand) python3 -c 'import os, random, sys
f = os.open(sys.argv[1], os.O_RDONLY); n = os.fstat(f).st_size; r = random.Random(os.uname().nodename)
for _ in range(500): os.pread(f, 4096, r.randrange(0, n - 4096))' "$D/big/10G.bin" ;;
big)  dd if="$D/big/10G.bin" of=/dev/null bs=16M status=none ;;
copy) dd if="$D/copy/4G.bin" of=/dev/null bs=128K status=none ;;
par)  for i in 1 2 3 4 5 6 7 8; do dd if="$D/par/1G.$i.bin" of=/dev/null bs=16M status=none & done; wait ;;
s1)   find "$D/small/s1" -type f -exec cat {} + > /dev/null ;;
s2)   find "$D/small/s2" -type f -print0 | xargs -0 -P16 -n50 cat > /dev/null ;;
esac
echo "$(hostname) $s $(date +%s.%N)"
EOF
# Copies the per-node script to every node of the job (no shared folder needed).
sbcast -f "$SRC" "$H"

# run <test> <label> <unit> <amount per node: bytes, files or reads>
run() {
	srun -N "$N" --ntasks-per-node=1 bash "$H" "$1" "$DATA" \
	| awk -v l="$2" -v u="$3" -v a="$4" '
		{ d = $3 - $2
		  if (NR == 1 || $2 < s0) s0 = $2; if ($3 > e1) e1 = $3
		  if (NR == 1 || d < mn) mn = d;   if (d > mx) mx = d }
		END { k = (u == "MB/s") ? 1e6 : 1; w = e1 - s0
		  printf "%-40s %6.1f s   all %7.0f %-7s   per node %5.0f..%-5.0f  (%d nodes)\n",
		         l, w, NR * a / w / k, u, a / mx / k, a / mn / k, NR }'
}

echo "$N nodes: $SLURM_JOB_NODELIST, $(nproc) cpus and $(free -g | awk '/Mem:/{print $2}') GiB RAM each, $(date -Is)"
echo "reading from: $DATA"
echo "mounted from: $(findmnt -no SOURCE,FSTYPE -T "$DATA") on $(findmnt -no TARGET -T "$DATA")"
echo "options:      $(findmnt -no OPTIONS -T "$DATA")"
echo

run list "list big par copy small (10010 files)" files/s 10010
run stat "ls -lR big par copy small (stat each)" files/s 10010
run rand "big/10G.bin: random 4K reads, 1 thread" reads/s 500
run big  "big/10G.bin: 1 reader, 16 MiB blocks"   MB/s    $((10 * G))
run copy "copy/4G.bin: 1 reader, 128 KiB blocks"  MB/s    $((4 * G))
run par  "par/1G.{1..8}.bin: 8 readers"           MB/s    $((8 * G))
run s1   "small/s1 (5000 x 100 KiB): 1 reader"    files/s 5000
run s2   "small/s2 (5000 x 100 KiB): 16 readers"  files/s 5000

srun -N "$N" --ntasks-per-node=1 rm -f "$H"
rm -f "$SRC"
exit 0
