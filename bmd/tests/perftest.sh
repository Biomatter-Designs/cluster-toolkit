#!/bin/bash
#SBATCH -J perftest
#SBATCH -p gcp-euw4-8c32rspot
#SBATCH --exclusive
#SBATCH -t 60
#SBATCH --chdir=/scratch
#SBATCH -o /scratch/%j/perftest.txt
# Read speed of a shared data folder (made by make-perfdata.sh), one node.
# Reads only. Arg: data folder (default /mnt/shared/_perftest).
# Another cluster: sbatch -p <partition> --chdir="$HOME" -o "$HOME/perftest-%j.txt" perftest.sh <folder>
set -u
DATA=${1:-/mnt/shared/_perftest}
G=1073741824

now()  { date +%s.%N; }
mbps() { awk -v l="$1" -v b="$2" -v s="$3" -v e="$4" 'BEGIN{d=e-s; printf "%-52s %7.1f s %8.0f MB/s\n", l, d, b/d/1e6}'; }
fps()  { awk -v l="$1" -v n="$2" -v s="$3" -v e="$4" 'BEGIN{d=e-s; printf "%-52s %7.1f s %8.0f files/s\n", l, d, n/d}'; }

[[ -f $DATA/big/10G.bin ]] || { echo "no test data in $DATA"; exit 1; }
T=("$DATA/big" "$DATA/par" "$DATA/copy" "$DATA/small")
echo "host $(hostname), $(nproc) cpus, $(free -g | awk '/Mem:/{print $2}') GiB RAM, $(date -Is)"
echo "reading from: $DATA"
echo "mounted from: $(findmnt -no SOURCE,FSTYPE -T "$DATA") on $(findmnt -no TARGET -T "$DATA")"
echo "options:      $(findmnt -no OPTIONS -T "$DATA")"
echo

# 1. Metadata
s=$(now); n=$(find "${T[@]}" -type f | wc -l); e=$(now); fps "list big par copy small ($n files)" "$n" "$s" "$e"
s=$(now); ls -lR "${T[@]}" > /dev/null; e=$(now);         fps "ls -lR big par copy small (stat each)" "$n" "$s" "$e"

# 2. Random 4 KiB reads in the big file (databases, indexes)
python3 - "$DATA/big/10G.bin" <<'EOF'
import os, random, sys, time
f = os.open(sys.argv[1], os.O_RDONLY); size = os.fstat(f).st_size; r = random.Random(1); k = 500
s = time.time()
for _ in range(k): os.pread(f, 4096, r.randrange(0, size - 4096))
d = time.time() - s
print(f"{'big/10G.bin: random 4K reads, 1 thread':52s} {d:7.1f} s {k/d:8.0f} reads/s ({d/k*1000:.1f} ms each)")
EOF

# 3. One big file, one reader, large blocks
s=$(now); dd if="$DATA/big/10G.bin" of=/dev/null bs=16M status=none; e=$(now); mbps "big/10G.bin: 1 reader, 16 MiB blocks" $((10*G)) "$s" "$e"

# 4. One file, one reader, small blocks (how cp, cat and most programs read)
s=$(now); dd if="$DATA/copy/4G.bin" of=/dev/null bs=128K status=none; e=$(now); mbps "copy/4G.bin: 1 reader, 128 KiB blocks" $((4*G)) "$s" "$e"

# 5. Eight files in parallel
s=$(now)
for i in 1 2 3 4 5 6 7 8; do dd if="$DATA/par/1G.$i.bin" of=/dev/null bs=16M status=none & done
wait; e=$(now); mbps "par/1G.{1..8}.bin: 8 readers" $((8*G)) "$s" "$e"

# 6. Small files (100 KiB): one reader, then 16
s=$(now); find "$DATA/small/s1" -type f -exec cat {} + > /dev/null; e=$(now)
fps "small/s1 (5000 x 100 KiB): 1 reader" 5000 "$s" "$e"
s=$(now); find "$DATA/small/s2" -type f -print0 | xargs -0 -P16 -n50 cat > /dev/null; e=$(now)
fps "small/s2 (5000 x 100 KiB): 16 readers" 5000 "$s" "$e"

exit 0
