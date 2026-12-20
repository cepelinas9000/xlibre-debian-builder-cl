#!/bin/bash

echo "This build for ubuntu"

export SBUILD_TMPDIR=/var/tmp

rm -rf out

SUITE=resolute ./03-build-all.sh
./05-repo-restructure.py -I out -s resolute -O /tmp/ubuntu-resolute
rm -rf out


SUITE=stonking ./03-build-all.sh
./05-repo-restructure.py -I out -s stonking -O /tmp/ubuntu-stonking
rm -rf out

SUITE=noble ./03-build-all.sh
./05-repo-restructure.py -I out -s noble -O /tmp/ubuntu-noble
rm -rf out


./05-repo-restructure.py  -I /tmp/ubuntu-noble -s noble -I /tmp/ubuntu-stonking -s stonking -I /tmp/ubuntu-resolute -s resolute -O /tmp/ubuntu-merged
