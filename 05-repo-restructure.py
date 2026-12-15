#!/usr/bin/env python3
"""
05-repo-restructure.py - Convert flat deb repos into a proper APT suite repository.

Supports incremental merges into an existing destination, and optionally
signs Release metadata AND individual .deb packages.

Pipeline (ordering matters):
    1. Copy .deb files from input into the pool.
    2. Sign .debs in the touched pools (this changes their bytes/size!).
    3. (Re)compute Size/SHA256/SHA512 for every stanza from the *final*
       .deb in the pool, then write Packages/Packages.gz.
       Legacy MD5sum/SHA1 fields are dropped.
    4. Build Release, sign InRelease / Release.gpg.

Because signing a .deb alters the file, Packages must be generated AFTER
signing. Otherwise APT reports "Hash Sum mismatch" when it downloads a
signed .deb whose hash no longer matches the index.

Example:
    ./restructure.sh -I out -O /work/devuan-repo -s excalibur -k KEYID \
                     --sign-debs devuan

if ckey password protected:
export GPG_TTY=$(tty)
"""

import argparse
import gzip
import hashlib
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


# Hash fields we emit. MD5sum / SHA1 are intentionally dropped.
HASH_FIELDS = ("Size", "SHA256", "SHA512")
LEGACY_HASH_FIELDS = ("MD5sum", "SHA1")


# ---------- Packages file helpers ----------

def parse_stanzas(text):
    stanzas, cur = [], []
    for line in text.splitlines():
        if not line.strip():
            if cur:
                stanzas.append(cur)
                cur = []
        else:
            cur.append(line)
    if cur:
        stanzas.append(cur)
    return stanzas


def get_field(stanza, field):
    prefix = field + ":"
    for line in stanza:
        if line.startswith(prefix):
            return line[len(prefix):].strip()
    return None


def rewrite_stanza(stanza, pool_prefix):
    out = []
    for line in stanza:
        if line.startswith("Filename:"):
            fn = line.split(":", 1)[1].strip()
            out.append(f"Filename: {pool_prefix}{os.path.basename(fn)}")
        else:
            out.append(line)
    return out


def stanza_key(stanza):
    return (
        get_field(stanza, "Package"),
        get_field(stanza, "Version"),
        get_field(stanza, "Architecture"),
    )


def merge_stanzas(existing_text, new_stanzas):
    by_key = {}
    if existing_text:
        for s in parse_stanzas(existing_text):
            by_key[stanza_key(s)] = s
    for s in new_stanzas:
        by_key[stanza_key(s)] = s
    return list(by_key.values())


def find_deb(src_dir, filename):
    for c in (src_dir / filename,
              src_dir / filename.lstrip("./"),
              src_dir / os.path.basename(filename)):
        if c.is_file():
            return c
    return None


# ---------- Hash / checksum helpers ----------

def compute_hashes(path):
    """
    Compute Size / SHA256 / SHA512 from the actual file bytes.
    Only these fields are emitted; MD5sum and SHA1 are deliberately omitted.
    """
    data = path.read_bytes()
    return {
        "Size":   str(len(data)),
        "SHA256": hashlib.sha256(data).hexdigest(),
        "SHA512": hashlib.sha512(data).hexdigest(),
    }


def refresh_stanza_hashes(stanza, deb_path):
    """
    Replace hash fields in a stanza with values computed from the actual
    .deb file. Only Size/SHA256/SHA512 are kept; MD5sum and SHA1 are
    dropped. Missing fields are added.
    """
    h = compute_hashes(deb_path)
    wanted = set(HASH_FIELDS)

    out = []
    seen = set()
    for line in stanza:
        field = line.split(":", 1)[0]
        if field in LEGACY_HASH_FIELDS:
            # Strip legacy hash fields.
            continue
        if field in wanted:
            if field in seen:
                continue
            out.append(f"{field}: {h[field]}")
            seen.add(field)
        else:
            out.append(line)

    # Append any wanted fields that were missing entirely.
    for field in HASH_FIELDS:
        if field not in seen:
            out.append(f"{field}: {h[field]}")

    return out


# ---------- Directory helpers ----------

def discover_suite_components(suite_dir):
    components = set()
    if not suite_dir.is_dir():
        return components
    for c1 in suite_dir.iterdir():
        if not c1.is_dir() or c1.name == "by-hash":
            continue
        for c2 in c1.iterdir():
            if not c2.is_dir():
                continue
            if any(p.name.startswith("binary-") and p.is_dir() for p in c2.iterdir()):
                components.add(f"{c1.name}/{c2.name}")
    return sorted(components)


def discover_suite_arches(suite_dir, component_list):
    arches = set()
    for comp in component_list:
        for p in (suite_dir / comp).iterdir():
            if p.is_dir() and p.name.startswith("binary-"):
                arches.add(p.name[len("binary-"):])
    return arches


def write_packages(archdir, stanzas):
    content = "\n\n".join("\n".join(s) for s in stanzas) + "\n"
    (archdir / "Packages").write_text(content)
    with gzip.open(archdir / "Packages.gz", "wt", encoding="utf-8") as f:
        f.write(content)


# ---------- Deb signing helpers ----------

def find_deb_signer():
    if shutil.which("debsigs"):
        return "debsigs"
    if shutil.which("dpkg-sig"):
        return "dpkg-sig"
    return None


def deb_is_signed(path):
    """Check whether a .deb already carries a signature."""
    r = subprocess.run(["dpkg-deb", "--ctrl-tarfile", str(path)],
                       capture_output=True)
    # Signed debs have a control member named _gpg<role> (e.g. _gpgorigin).
    return b"_gpg" in r.stdout


def sign_deb(path, key, tool):
    if tool == "debsigs":
        subprocess.run(["debsigs", "--sign=origin", "-k", key, str(path)],
                       check=True, capture_output=True)
    elif tool == "dpkg-sig":
        subprocess.run(["dpkg-sig", "--sign", "builder", "-k", key, str(path)],
                       check=True, capture_output=True)


# ---------- Release / signing ----------

def build_release(suite_dir, suite, codename, components, arches, key):
    release_file = suite_dir / "Release"
    if release_file.exists():
        release_file.unlink()

    cmd = [
        "apt-ftparchive",
        f"-oAPT::FTPArchive::Release::Suite={suite}",
        f"-oAPT::FTPArchive::Release::Codename={suite}",
        f"-oAPT::FTPArchive::Release::Architectures={' '.join(arches)}",
        f"-oAPT::FTPArchive::Release::Components={' '.join(components)}",
        f"-oAPT::FTPArchive::Release::Origin={codename}",
        f"-oAPT::FTPArchive::Release::Label={codename}",
        "release", str(suite_dir),
    ]
    with tempfile.NamedTemporaryFile(delete=False) as tf:
        tmp = Path(tf.name)
    try:
        with open(tmp, "wb") as f:
            subprocess.run(cmd, stdout=f, check=True)
        shutil.move(str(tmp), str(release_file))
    finally:
        if tmp.exists():
            tmp.unlink()

    for sig in ("InRelease", "Release.gpg"):
        p = suite_dir / sig
        if p.exists():
            p.unlink()

    if key:
        subprocess.run([
            "gpg", "--batch", "--yes", "--default-key", key,
            "--digest-algo", "SHA512",
            "--clearsign", "-o", str(suite_dir / "InRelease"), str(release_file),
        ], check=True)
        subprocess.run([
            "gpg", "--batch", "--yes", "--default-key", key,
            "--digest-algo", "SHA512",
            "--detach-sign", "-o", str(suite_dir / "Release.gpg"),
            str(release_file),
        ], check=True)


# ---------- main ----------

def main():
    ap = argparse.ArgumentParser(
        description="Restructure flat deb repos into an APT suite repository."
    )
    ap.add_argument("-I", dest="input", required=True, help="input dir")
    ap.add_argument("-O", dest="output", required=True, help="output dir")
    ap.add_argument("-s", dest="suite", required=True,
                    help="suite name (required, e.g. excalibur)")
    ap.add_argument("-k", dest="key", default=None,
                    help="GPG key ID; required for -S, used to sign Release")
    ap.add_argument("-S", "--sign-debs", action="store_true",
                    help="sign every unsigned .deb in the pool (requires -k)")
    ap.add_argument("--force-deb-resign", action="store_true",
                    help="with -S, re-sign .debs that are already signed")
    ap.add_argument("-A", dest="arches", default=None,
                    help="space-separated list of arches to publish")
    ap.add_argument("codename", nargs="?", default="custom",
                    help="distribution codename for Origin/Label")
    args = ap.parse_args()

    inp = Path(args.input)
    out = Path(args.output)

    if not inp.is_dir():
        sys.exit(f"error: input directory not found: {inp}")
    if not shutil.which("apt-ftparchive"):
        sys.exit("error: apt-ftparchive not found (install apt-utils)")
    if args.key and not shutil.which("gpg"):
        sys.exit("error: gpg not found")

    # Validate signing options up front.
    deb_signer = None
    if args.sign_debs:
        if not args.key:
            sys.exit("error: --sign-debs requires -k KEYID")
        deb_signer = find_deb_signer()
        if not deb_signer:
            sys.exit("error: --sign-debs requires debsigs or dpkg-sig")
        if not shutil.which("dpkg-deb"):
            sys.exit("error: dpkg-deb is required to check deb signatures")

    suite = args.suite
    suite_dir = out / "dists" / suite
    suite_dir.mkdir(parents=True, exist_ok=True)

    # Locate input components.
    input_components = []
    for c1 in sorted(p for p in inp.iterdir() if p.is_dir()):
        for c2 in sorted(p for p in c1.iterdir() if p.is_dir()):
            if (c2 / "Packages").is_file():
                input_components.append((c1.name, c2.name, c2))

    if not input_components:
        sys.exit("error: no components found (expect <c1>/<c2>/Packages)")

    added = 0
    skipped_missing = 0
    skipped_collision = 0

    # ------------------------------------------------------------------
    # Phase 1: copy .debs into the pool, tracking which stanzas belong
    # to which (component, arch). No Packages writing yet.
    # ------------------------------------------------------------------
    components_to_process = []  # list of (comp, pool, by_arch)

    for name1, name2, src_dir in input_components:
        comp = f"{name1}/{name2}"
        pool = out / "pool" / comp
        pool.mkdir(parents=True, exist_ok=True)

        stanzas = parse_stanzas((src_dir / "Packages").read_text())
        by_arch = {}

        for stanza in stanzas:
            arch = get_field(stanza, "Architecture")
            pkg = get_field(stanza, "Package")
            fn = get_field(stanza, "Filename")
            if not arch or not fn:
                continue
            if args.arches and arch not in args.arches.split():
                continue

            deb_src = find_deb(src_dir, fn)
            if deb_src is None:
                print(f"warning: {comp}: {pkg} ({arch}): {fn} not found, skipping",
                      file=sys.stderr)
                skipped_missing += 1
                continue

            dst = pool / deb_src.name
            if dst.exists():
                if dst.stat().st_size != deb_src.stat().st_size:
                    print(f"warning: {dst} already exists with different size "
                          f"- skipping", file=sys.stderr)
                    skipped_collision += 1
                    continue
            else:
                shutil.copy2(deb_src, dst)

            added += 1
            by_arch.setdefault(arch, []).append(stanza)

        components_to_process.append((comp, pool, by_arch))

    # ------------------------------------------------------------------
    # Phase 2: sign .debs in the pools we touched.
    # MUST happen before Packages are (re)generated, because signing
    # changes the .deb bytes -> changes Size and all checksums.
    # ------------------------------------------------------------------
    signed = 0
    already_signed = 0
    if args.sign_debs:
        for comp, pool, _ in components_to_process:
            for deb in sorted(pool.glob("*.deb")):
                if deb_is_signed(deb) and not args.force_deb_resign:
                    already_signed += 1
                    continue
                sign_deb(deb, args.key, deb_signer)
                signed += 1
                print(f"signed: {deb}")

    # ------------------------------------------------------------------
    # Phase 3: merge stanzas and refresh hashes from the *final* .debs,
    # then write Packages / Packages.gz.
    #
    # Only SHA256 and SHA512 hash fields are emitted; legacy MD5sum and
    # SHA1 fields are stripped.
    # ------------------------------------------------------------------
    for comp, pool, by_arch in components_to_process:
        for arch, new_stanzas in by_arch.items():
            archdir = suite_dir / comp / f"binary-{arch}"
            archdir.mkdir(parents=True, exist_ok=True)
            existing_file = archdir / "Packages"
            existing_text = existing_file.read_text() if existing_file.exists() else ""

            rewritten = [rewrite_stanza(s, f"pool/{comp}/") for s in new_stanzas]
            merged = merge_stanzas(existing_text, rewritten)

            refreshed = []
            for stanza in merged:
                fn = get_field(stanza, "Filename")
                if fn:
                    deb_path = pool / os.path.basename(fn)
                    if deb_path.is_file():
                        stanza = refresh_stanza_hashes(stanza, deb_path)
                refreshed.append(stanza)

            write_packages(archdir, refreshed)

        # Also refresh Packages files for arches that already existed but
        # weren't in this run's input (e.g. after --force-deb-resign).
        if args.sign_debs:
            existing_arches = set()
            comp_dir = suite_dir / comp
            if comp_dir.is_dir():
                for p in comp_dir.iterdir():
                    if p.is_dir() and p.name.startswith("binary-"):
                        existing_arches.add(p.name[len("binary-"):])

            for arch in existing_arches - set(by_arch.keys()):
                archdir = suite_dir / comp / f"binary-{arch}"
                existing_file = archdir / "Packages"
                if not existing_file.is_file():
                    continue
                refreshed = []
                for stanza in parse_stanzas(existing_file.read_text()):
                    fn = get_field(stanza, "Filename")
                    if fn:
                        deb_path = pool / os.path.basename(fn)
                        if deb_path.is_file():
                            stanza = refresh_stanza_hashes(stanza, deb_path)
                    refreshed.append(stanza)
                write_packages(archdir, refreshed)

    # ------------------------------------------------------------------
    # Phase 4: rebuild Release (consistent with the refreshed Packages
    # files) and sign it with SHA512 digest.
    # ------------------------------------------------------------------
    all_components = discover_suite_components(suite_dir)
    arches = discover_suite_arches(suite_dir, all_components)
    if args.arches:
        arches = {a for a in arches if a in args.arches.split()}
    arches = sorted(arches)

    build_release(suite_dir, suite, args.codename, all_components, arches, args.key)

    # --- report ---
    print(f"Repository:    {out}")
    print(f"Suite:         {suite}")
    print(f"Components:    {' '.join(all_components)}")
    print(f"Architectures: {' '.join(arches)}")
    print(f"Added:         {added} package entries")
    if args.sign_debs:
        print(f"Debs signed:   {signed} ({already_signed} already signed, skipped)")
    if skipped_missing:
        print(f"Skipped (missing deb):    {skipped_missing}")
    if skipped_collision:
        print(f"Skipped (pool collision): {skipped_collision}")


if __name__ == "__main__":
    main()