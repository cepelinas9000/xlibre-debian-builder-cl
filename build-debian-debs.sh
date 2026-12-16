#!/bin/bash

echo "This build forky, trixie and bookwork"

export SBUILD_TMPDIR=/var/tmp

rm -rf out

SUITE=forky PROFILES="modern" ./03-build-all.sh
./05-repo-restructure.py -I out -s forky -O /tmp/debian-forky
rm -rf out


SUITE=trixie PROFILES="modern" ./03-build-all.sh
./05-repo-restructure.py -I out -s trixie -O /tmp/debian-trixie
rm -rf out

BACKPORTS=1 SUITE=bookworm PROFILES="modern" ./03-build-all.sh
./05-repo-restructure.py -I out -s bookworm -O /tmp/debian-bookworm
rm -rf out
