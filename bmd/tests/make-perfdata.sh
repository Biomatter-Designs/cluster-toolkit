#!/bin/bash
# Test data for perftest.sh / perftest-n.sh, random (nothing compresses):
#   big/10G.bin, par/1G.{1..8}.bin, copy/4G.bin, small/s1 + small/s2 (5000 x 100 KiB each)
# Usage: make-perfdata.sh gs://bucket/prefix   or   make-perfdata.sh /some/folder
# Safe to run again: whatever is already there is skipped.
set -euo pipefail
dest=${1:?usage: make-perfdata.sh gs://bucket/prefix or /folder}

put() {   # put <name> <size>
	if [[ $dest == gs://* ]]; then
		if gcloud storage objects describe "$dest/$1" > /dev/null 2>&1; then
			echo "have  $1"; return
		fi
		head -c "$2" /dev/urandom | gcloud storage cp - "$dest/$1"
	else
		if [[ -f $dest/$1 ]]; then echo "have  $1"; return; fi
		mkdir -p "$(dirname "$dest/$1")"
		head -c "$2" /dev/urandom > "$dest/$1.part"
		mv "$dest/$1.part" "$dest/$1"
	fi
	echo "wrote $1"
}

put big/10G.bin 10G
for i in 1 2 3 4 5 6 7 8; do put "par/1G.$i.bin" 1G; done
put copy/4G.bin 4G

tmp=$(mktemp -d)
for d in s1 s2; do
	mkdir "$tmp/$d"
	head -c $((5000 * 102400)) /dev/urandom | split -b 102400 -a 4 -d - "$tmp/$d/f"
done
if [[ $dest == gs://* ]]; then
	gcloud storage cp -r --no-clobber "$tmp/s1" "$tmp/s2" "$dest/small/"
else
	mkdir -p "$dest/small"
	cp -rn "$tmp/s1" "$tmp/s2" "$dest/small/"
fi
rm -rf "$tmp"
echo "wrote small/s1, small/s2"
echo "done"
