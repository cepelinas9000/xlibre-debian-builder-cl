#!/usr/bin/env python3
"""
05-repo-restructure.py - Convert flat deb repos into a proper APT suite repository.

Supports incremental merges, multi-suite/repository merges with per-suite pool
layout to avoid pool filename clashes, and optional signing of Release metadata
and individual .deb packages.

Pipeline (ordering matters):
    1. Copy .deb files from input into the pool.
    2. Sign .debs in the touched pools (this changes their bytes/size!).
    3. (Re)compute Size/SHA256/SHA512 for every stanza from the *final*
       .deb in the pool, then write Packages/Packages.gz.
       Legacy MD5sum/SHA1 fields are dropped.
    4. Build Release, sign InRelease / Release.gpg.

Pool layout:
    - Single-suite mode (default):      pool/<c1>/<c2>/<file>.deb
    - Multi-suite mode (auto-enabled):  pool/<suite>/<c1>/<c2>/<file>.deb

Multi-suite mode is auto-enabled when more than one -I/-s pair is given,
when any input repo already uses suite-scoped pools (detected from
pool/<suite>/...), or can be forced with --suite-pools.  It is the correct
choice whenever two suites may ship different content under the same package
filename -- for example when merging debian-forky and debian-trixie which
both carry xserver-xlibre-core-dbgsym_25.2.2-1_amd64.deb but might have been
built from different sources.

`-s` semantics:
    - Explicit:      -I <dir> -s <suite> (paired positionally). Required for
                     flat or shared-pool repos.
    - Auto:          -I <suite-pooled-repo>  (no -s). Suites are discovered
                     from pool/<suite>/<c1>/<c2>/*.deb; requires every
                     discovered suite to also have dists/<suite>/.

Input layouts:
    Flat:          <input>/<c1>/<c2>/Packages + .deb files alongside
    Restructured:  <input>/dists/<suite>/<c1>/<c2>/binary-<arch>/Packages
                   with .debs at <input>/<Filename field> (either shared
                   pool/<c1>/<c2>/ or suite pool pool/<suite>/<c1>/<c2>/)

GPG handling:
    - When -k is given, the passphrase is prompted once at start (getpass).
      A `gpg`/`gpg2` wrapper is installed on PATH that prepends
      `--pinentry-mode loopback --passphrase-file <pw>` to every gpg
      invocation.  This makes every gpg call (ours, debsigs', dpkg-sig's)
      non-interactive and safe for parallel signing: no pinentry prompt,
      no reliance on gpg-agent cache TTLs or races.
    - .deb signing runs in parallel; use -j/--jobs to cap workers.

Examples:

    # Single suite (backwards-compatible; shared pool)
    ./restructure.sh -I out -O /work/devuan-repo -s excalibur -k KEYID \
                     --sign-debs --codename devuan

    # Merge two suites in one run (suite-pools auto-enabled)
    ./restructure.sh \
        -I out-forky    -s forky \
        -I out-trixie   -s trixie \
        -O /work/merged-repo -k KEYID --sign-debs --codename devuan

    # Merge two already-restructured repos
    ./restructure.sh \
        -I debian-forky  -s forky \
        -I debian-trixie -s trixie \
        -O /work/merged-repo -k KEYID

    # Re-sign an existing suite-pool repo in place (suites auto-detected):
    # repo already has pool/{bookworm,forky,trixie}/... so -s is redundant.
    ./restructure.sh \
        -I /work/merged-repo -O /work/merged-repo \
        -k NEWKEYID --sign-debs --force-deb-resign

    # Same, restricted to a subset of suites via -s:
    ./restructure.sh \
        -I /work/merged-repo -O /work/merged-repo \
        -s forky -s trixie \
        -k NEWKEYID --sign-debs --force-deb-resign

Note: `--codename` replaced the previous positional codename argument.  If not
given, each suite defaults to using its own name for Origin/Label.
"""

import argparse
import getpass
import gzip
import hashlib
import os
import shutil
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor, as_completed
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
    """Locate a .deb for a flat-layout component."""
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


def same_content(a, b):
    """True if two files are the same file or have identical content."""
    try:
        if a.samefile(b):
            return True
    except OSError:
        pass
    return compute_hashes(a)["SHA256"] == compute_hashes(b)["SHA256"]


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
            continue
        if field in wanted:
            if field in seen:
                continue
            out.append(f"{field}: {h[field]}")
            seen.add(field)
        else:
            out.append(line)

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


def _has_suite_pool_structure(suite_pool_dir):
    """True iff suite_pool_dir has <c1>/<c2>/*.deb at depth 2."""
    for c1 in suite_pool_dir.iterdir():
        if not c1.is_dir():
            continue
        for c2 in c1.iterdir():
            if not c2.is_dir():
                continue
            for f in c2.iterdir():
                if f.is_file() and f.suffix == ".deb":
                    return True
    return False


def input_uses_suite_pools(inp, suite):
    """
    Return True if `inp` uses suite-scoped pools for the named suite.

    Distinguishes the two layouts by depth from pool/<suite>/:

      Shared-pool (c1 coincidentally == suite):
          pool/<suite>/<c2>/<file>.deb        -> depth 1  (False)
      Suite-pool:
          pool/<suite>/<c1>/<c2>/<file>.deb   -> depth 2  (True)

    Symlinks are followed (explicit -s remains authoritative).
    """
    pool_suite = inp / "pool" / suite
    if not pool_suite.is_dir():
        return False
    return _has_suite_pool_structure(pool_suite)


def detect_pooled_suites(inp):
    """
    Auto-detect suites from a suite-pool repo: pool/<suite>/<c1>/<c2>/*.deb.

    Symlinked suite dirs are skipped to avoid duplicate processing -- use
    explicit -s if you really want to process a symlinked pool suite.
    """
    pool_root = inp / "pool"
    if not pool_root.is_dir():
        return []
    return sorted(
        p.name for p in pool_root.iterdir()
        if p.is_dir() and not p.is_symlink() and _has_suite_pool_structure(p)
    )


def detect_dists_suites(inp):
    """Sorted list of suite names from dists/ subdirs (for warning context)."""
    dists = inp / "dists"
    if not dists.is_dir():
        return []
    return sorted(p.name for p in dists.iterdir() if p.is_dir())


# ---------- GPG passphrase wrapper ----------

class GpgPassphraseEnv:
    """
    Context manager that installs a `gpg`/`gpg2` wrapper on PATH.

    The wrapper prepends `--pinentry-mode loopback --passphrase-file <pw>`
    to every invocation, so any gpg call (ours, debsigs', dpkg-sig's) is
    satisfied from the file, with no pinentry and no agent cache dependency.
    Safe for parallel signing: every child process reads the same file.
    """

    def __init__(self, passphrase):
        self.passphrase = passphrase
        self.tmpdir = None
        self.old_path = None

    def __enter__(self):
        self.tmpdir = tempfile.mkdtemp(prefix="gpgwrap.")
        pw_file = Path(self.tmpdir) / "passphrase"
        pw_file.write_text(self.passphrase)
        os.chmod(pw_file, 0o600)

        real_gpg = shutil.which("gpg")
        if not real_gpg:
            shutil.rmtree(self.tmpdir, ignore_errors=True)
            raise RuntimeError("gpg not found on PATH")

        # Only add --pinentry-mode on gpg >= 2.1 (older default to loopback).
        include_loopback = self._gpg_supports_loopback(real_gpg)
        loopback = "--pinentry-mode loopback " if include_loopback else ""

        script = (
            "#!/bin/sh\n"
            f'exec "{real_gpg}" {loopback}'
            f'--passphrase-file "{pw_file}" "$@"\n'
        )
        for name in ("gpg", "gpg2"):
            w = Path(self.tmpdir) / name
            w.write_text(script)
            w.chmod(0o755)

        self.old_path = os.environ.get("PATH", "")
        os.environ["PATH"] = f"{self.tmpdir}{os.pathsep}{self.old_path}"

    def __exit__(self, *exc):
        if self.old_path is not None:
            os.environ["PATH"] = self.old_path
        if self.tmpdir:
            shutil.rmtree(self.tmpdir, ignore_errors=True)

    @staticmethod
    def _gpg_supports_loopback(gpg_path):
        try:
            r = subprocess.run([gpg_path, "--version"],
                               capture_output=True, text=True)
            for tok in (r.stdout.splitlines()[0] if r.stdout else "").split():
                if tok[:1].isdigit():
                    major, minor = tok.split(".")[:2]
                    return (int(major), int(minor)) >= (2, 1)
        except Exception:
            pass
        return True  # assume modern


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
    return b"_gpg" in r.stdout


def sign_deb(path, key, tool):
    if tool == "debsigs":
        subprocess.run(["debsigs", "--sign=origin", "-k", key, str(path)],
                       check=True, capture_output=True)
    elif tool == "dpkg-sig":
        # dpkg-sig --sign *appends* a signature; remove any existing
        # 'builder' signature first so repeated re-signs don't accumulate.
        subprocess.run(["dpkg-sig", "--remove", "builder", str(path)],
                       capture_output=True)  # best-effort; ignore failure
        subprocess.run(["dpkg-sig", "--sign", "builder", "-k", key, str(path)],
                       check=True, capture_output=True)


def sign_debs_parallel(debs, key, tool, force_resign, max_workers=None):
    """
    Sign .debs concurrently.  The GpgPassphraseEnv wrapper on PATH makes
    every gpg invocation non-interactive, so no pinentry prompt can occur
    even when N children race.
    """
    if not debs:
        return 0, 0, 0
    if max_workers is None:
        max_workers = max(1, min(8, os.cpu_count() or 4))

    def _one(deb):
        try:
            if deb_is_signed(deb) and not force_resign:
                return (deb, "already_signed")
            sign_deb(deb, key, tool)
            return (deb, "signed")
        except subprocess.CalledProcessError as e:
            msg = (e.stderr or b"").decode(errors="replace").strip()
            return (deb, f"error: {msg or e}")
        except Exception as e:  # noqa: BLE001
            return (deb, f"error: {e}")

    signed = already = failed = 0
    with ThreadPoolExecutor(max_workers=max_workers) as ex:
        futs = [ex.submit(_one, d) for d in debs]
        for fut in as_completed(futs):
            deb, status = fut.result()
            if status == "signed":
                signed += 1
                print(f"signed: {deb}")
            elif status == "already_signed":
                already += 1
            else:
                failed += 1
                print(f"warning: {deb}: {status}", file=sys.stderr)
    return signed, already, failed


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


# ---------- Input discovery (flat + restructured) ----------

def discover_input_groups(inp, suite, allowed_arches):
    """
    Discover input package groups.

    Yields (c1, c2, arch, [(stanza, deb_src_path_or_None), ...]).
    """
    dists_suite = inp / "dists" / suite
    if dists_suite.is_dir():
        yield from _discover_restructured(inp, dists_suite, allowed_arches)
    else:
        yield from _discover_flat(inp, allowed_arches)


def _discover_restructured(repo_root, dists_suite, allowed_arches):
    suite_name = dists_suite.name
    for c1 in sorted(p for p in dists_suite.iterdir() if p.is_dir()):
        if c1.name == "by-hash":
            continue
        for c2 in sorted(p for p in c1.iterdir() if p.is_dir()):
            for archdir in sorted(c2.iterdir()):
                if not archdir.is_dir() or not archdir.name.startswith("binary-"):
                    continue
                arch = archdir.name[len("binary-"):]
                if allowed_arches and arch not in allowed_arches:
                    continue
                pkgs_file = archdir / "Packages"
                if not pkgs_file.is_file():
                    continue
                entries = []
                for stanza in parse_stanzas(pkgs_file.read_text()):
                    fn = get_field(stanza, "Filename")
                    deb_src = None
                    if fn:
                        # Preferred: Filename is a path relative to repo root.
                        cand = repo_root / fn
                        if cand.is_file():
                            deb_src = cand
                        else:
                            # Fallback: locate via pool layout, trying
                            # suite-pool first, then shared-pool.
                            basename = os.path.basename(fn)
                            for fallback in (
                                repo_root / "pool" / suite_name / c1.name / c2.name / basename,
                                repo_root / "pool" / c1.name / c2.name / basename,
                            ):
                                if fallback.is_file():
                                    deb_src = fallback
                                    break
                    entries.append((stanza, deb_src))
                if entries:
                    yield c1.name, c2.name, arch, entries


def _discover_flat(inp, allowed_arches):
    for c1 in sorted(p for p in inp.iterdir() if p.is_dir()):
        for c2 in sorted(p for p in c1.iterdir() if p.is_dir()):
            pkgs_file = c2 / "Packages"
            if not pkgs_file.is_file():
                continue
            by_arch = {}
            for stanza in parse_stanzas(pkgs_file.read_text()):
                arch = get_field(stanza, "Architecture")
                if not arch or (allowed_arches and arch not in allowed_arches):
                    continue
                fn = get_field(stanza, "Filename")
                deb_src = find_deb(c2, fn) if fn else None
                by_arch.setdefault(arch, []).append((stanza, deb_src))
            for arch, entries in sorted(by_arch.items()):
                yield c1.name, c2.name, arch, entries


# ---------- Pool path helpers ----------

def pool_path(out, suite, comp, suite_pools):
    """Return the pool directory for a component."""
    if suite_pools:
        return out / "pool" / suite / comp
    return out / "pool" / comp


def pool_prefix(suite, comp, suite_pools):
    """Return the Filename prefix (relative to repo root) for a component."""
    if suite_pools:
        return f"pool/{suite}/{comp}/"
    return f"pool/{comp}/"


def resolve_deb_path(out, fn, pool_dir):
    """Resolve a .deb path from a Filename field, with fallback to pool_dir."""
    cand = out / fn
    if cand.is_file():
        return cand
    cand = pool_dir / os.path.basename(fn)
    if cand.is_file():
        return cand
    return None


# ---------- main ----------

def main():
    print("If gpg returns error=2 probably need unlock key. Export in console GPG_TTY=$(tty) ");
    ap = argparse.ArgumentParser(
        description="Restructure flat deb repos into an APT suite repository."
    )
    ap.add_argument("-I", dest="inputs", required=True, action="append",
                    help="input dir (repeatable; one per suite, or one per "
                         "suite-pooled repo when -s is omitted)")
    ap.add_argument("-O", dest="output", required=True, help="output dir")
    ap.add_argument("-s", dest="suites", action="append",
                    help="suite name (repeatable; paired positionally with "
                         "-I). Optional when the input already uses suite-pool "
                         "layout: suites are then auto-detected from "
                         "pool/<suite>/<c1>/<c2>/*.deb. Required for non-pooled "
                         "(flat or shared-pool) repos.")
    ap.add_argument("-k", dest="key", default=None,
                    help="GPG key ID; required for -S, used to sign Release")
    ap.add_argument("-S", "--sign-debs", action="store_true",
                    help="sign every unsigned .deb in the pool (requires -k)")
    ap.add_argument("--force-deb-resign", action="store_true",
                    help="with -S, re-sign .debs that are already signed")
    ap.add_argument("-j", "--jobs", type=int, default=None,
                    help="max parallel deb-signing jobs "
                         "(default: min(8, cpu_count))")
    ap.add_argument("-A", dest="arches", default=None,
                    help="space-separated list of arches to publish")
    ap.add_argument("--suite-pools", action="store_true",
                    help="store pool files under pool/<suite>/<component>/ "
                         "to avoid clashes between suites "
                         "(auto-enabled when multiple -I/-s are given, when "
                         "the input already uses suite-scoped pools, or when "
                         "suites are auto-detected)")
    ap.add_argument("--codename", default=None,
                    help="distribution codename for Origin/Label "
                         "(default: same as suite name for each suite)")
    args = ap.parse_args()

    if args.force_deb_resign and not args.sign_debs:
        sys.exit("error: --force-deb-resign requires --sign-debs")

    # Validate inputs exist before any detection.
    for inp_str in args.inputs:
        if not Path(inp_str).is_dir():
            sys.exit(f"error: input directory not found: {inp_str}")

    allowed_arches = args.arches.split() if args.arches else None

    # ---------- Build the work list: [(inp_str, suite), ...] ----------
    work = []
    if args.suites:
        # Explicit -s: paired positionally with -I (unchanged behaviour).
        if len(args.inputs) != len(args.suites):
            sys.exit("error: number of -I and -s must match")
        work = list(zip(args.inputs, args.suites))
    else:
        # No -s: auto-detect suites from suite-pool layout.
        for inp_str in args.inputs:
            inp = Path(inp_str)
            detected = detect_pooled_suites(inp)
            if not detected:
                sys.exit(
                    f"error: -s is required ({inp_str} has no suite-pool "
                    f"layout: expected pool/<suite>/<c1>/<c2>/*.deb)"
                )
            # Pooled suites also need dists/<suite>/ for discovery/metadata.
            missing_dists = [s for s in detected
                             if not (inp / "dists" / s).is_dir()]
            if missing_dists:
                sys.exit(
                    f"error: {inp_str}: pooled suites missing dists/: "
                    f"{', '.join(missing_dists)}"
                )
            print(f"note: auto-detected suites in {inp_str}: "
                  f"{' '.join(detected)}")
            # Warn (informational) about dists suites that weren't pooled --
            # they are skipped unless -s is used explicitly.
            dists_suites = set(detect_dists_suites(inp))
            extra = sorted(dists_suites - set(detected))
            if extra:
                print(f"warning: {inp_str}: dists/ suites not detected as "
                      f"suite-pooled: {', '.join(extra)} "
                      f"(skipped; use -s to process explicitly)",
                      file=sys.stderr)
            for suite in detected:
                work.append((inp_str, suite))

    # Duplicate suite names across the whole run are ambiguous.
    suite_names = [suite for _, suite in work]
    if len(set(suite_names)) != len(suite_names):
        dups = sorted({s for s in suite_names if suite_names.count(s) > 1})
        sys.exit(f"error: duplicate suite names: {', '.join(dups)} "
                 f"(use -s to assign distinct suites per -I)")

    # ---------- Determine suite-pool mode ----------
    if args.suites:
        suite_pools = args.suite_pools or len(args.suites) > 1
        # Preserve previous change: auto-enable if the input is suite-pool.
        if not suite_pools:
            for inp_str, suite in work:
                if input_uses_suite_pools(Path(inp_str), suite):
                    suite_pools = True
                    print(f"note: detected suite-pool layout in {inp_str} "
                          f"(suite {suite}); enabling --suite-pools")
                    break
    else:
        # Auto-detection requires suite-pool layout, so always on.
        suite_pools = True

    out = Path(args.output)
    out.mkdir(parents=True, exist_ok=True)

    # ---------- Validate external tools ----------
    if not shutil.which("apt-ftparchive"):
        sys.exit("error: apt-ftparchive not found (install apt-utils)")
    if args.key and not shutil.which("gpg"):
        sys.exit("error: gpg not found")

    deb_signer = None
    if args.sign_debs:
        if not args.key:
            sys.exit("error: --sign-debs requires -k KEYID")
        deb_signer = find_deb_signer()
        if not deb_signer:
            sys.exit("error: --sign-debs requires debsigs or dpkg-sig")
        if not shutil.which("dpkg-deb"):
            sys.exit("error: dpkg-deb is required to check deb signatures")

    # ---------- GPG passphrase + wrapper (env lives for the whole run) ----------
    gpg_env = None
    if args.key:
        passphrase = getpass.getpass(f"GPG passphrase for key {args.key}: ")
        if not passphrase:
            sys.exit("error: empty passphrase not allowed")
        gpg_env = GpgPassphraseEnv(passphrase)
        gpg_env.__enter__()
        print("note: GPG passphrase loaded via wrapper "
              "(no pinentry prompts; safe for parallel signing)")

    # ---------- Process each (input, suite) pair ----------
    totals = {
        "added": 0,
        "signed": 0,
        "already_signed": 0,
        "skipped_missing": 0,
        "skipped_collision": 0,
        "skipped_same": 0,
    }

    try:
        for inp_str, suite in work:
            inp = Path(inp_str)
            suite_dir = out / "dists" / suite
            suite_dir.mkdir(parents=True, exist_ok=True)

            input_groups = list(discover_input_groups(inp, suite, allowed_arches))
            if not input_groups:
                sys.exit(f"error: no components found in {inp} "
                         f"(expected flat <c1>/<c2>/Packages or "
                         f"restructured dists/{suite}/...)")

            # Phase 1: copy .debs into the pool.
            comp_data = {}
            touched_pools = set()

            for c1, c2, arch, entries in input_groups:
                comp = f"{c1}/{c2}"
                pool = pool_path(out, suite, comp, suite_pools)
                prefix = pool_prefix(suite, comp, suite_pools)
                pool.mkdir(parents=True, exist_ok=True)
                touched_pools.add(pool)

                key = (comp, arch)
                if key not in comp_data:
                    comp_data[key] = (pool, prefix, [])

                for stanza, deb_src in entries:
                    pkg = get_field(stanza, "Package")
                    if deb_src is None:
                        print(f"warning: {suite}/{comp}: {pkg} ({arch}): "
                              f"deb not found, skipping", file=sys.stderr)
                        totals["skipped_missing"] += 1
                        continue

                    dst = pool / deb_src.name
                    if dst.exists():
                        if same_content(dst, deb_src):
                            totals["skipped_same"] += 1
                        else:
                            print(f"warning: {suite}/{comp}: {dst} exists with "
                                  f"different content - skipping", file=sys.stderr)
                            totals["skipped_collision"] += 1
                            continue
                    else:
                        shutil.copy2(deb_src, dst)

                    totals["added"] += 1
                    comp_data[key][2].append(stanza)

            # Phase 2: sign .debs in touched pools (parallel, non-interactive).
            if args.sign_debs:
                all_debs = []
                for pool in sorted(touched_pools):
                    all_debs.extend(sorted(pool.glob("*.deb")))
                s, a, f = sign_debs_parallel(
                    all_debs, args.key, deb_signer, args.force_deb_resign,
                    max_workers=args.jobs,
                )
                totals["signed"] += s
                totals["already_signed"] += a
                if f:
                    print(f"warning: {f} .deb(s) failed to sign",
                          file=sys.stderr)

            # Phase 3: merge stanzas + refresh hashes, write Packages.
            for (comp, arch), (pool, prefix, stanzas) in sorted(comp_data.items()):
                archdir = suite_dir / comp / f"binary-{arch}"
                archdir.mkdir(parents=True, exist_ok=True)
                existing_file = archdir / "Packages"
                existing_text = (existing_file.read_text()
                                 if existing_file.exists() else "")

                rewritten = [rewrite_stanza(s, prefix) for s in stanzas]
                merged = merge_stanzas(existing_text, rewritten)

                refreshed = []
                for stanza in merged:
                    fn = get_field(stanza, "Filename")
                    if fn:
                        deb_path = resolve_deb_path(out, fn, pool)
                        if deb_path:
                            stanza = refresh_stanza_hashes(stanza, deb_path)
                    refreshed.append(stanza)

                write_packages(archdir, refreshed)

            # Phase 3b: refresh existing arches not touched in this run.
            if args.sign_debs:
                for comp in {k[0] for k in comp_data}:
                    comp_dir = suite_dir / comp
                    if not comp_dir.is_dir():
                        continue
                    existing_arches = {
                        p.name[len("binary-"):]
                        for p in comp_dir.iterdir()
                        if p.is_dir() and p.name.startswith("binary-")
                    }
                    touched_arches = {k[1] for k in comp_data if k[0] == comp}
                    for arch in existing_arches - touched_arches:
                        archdir = comp_dir / f"binary-{arch}"
                        existing_file = archdir / "Packages"
                        if not existing_file.is_file():
                            continue
                        pool = pool_path(out, suite, comp, suite_pools)
                        refreshed = []
                        for stanza in parse_stanzas(existing_file.read_text()):
                            fn = get_field(stanza, "Filename")
                            if fn:
                                deb_path = resolve_deb_path(out, fn, pool)
                                if deb_path:
                                    stanza = refresh_stanza_hashes(stanza, deb_path)
                            refreshed.append(stanza)
                        write_packages(archdir, refreshed)

            # Phase 4: rebuild Release for this suite.
            all_components = discover_suite_components(suite_dir)
            arches = discover_suite_arches(suite_dir, all_components)
            if allowed_arches:
                arches = {a for a in arches if a in allowed_arches}
            arches = sorted(arches)

            codename = args.codename or suite
            build_release(suite_dir, suite, codename, all_components, arches, args.key)

            print(f"[{suite}] components: {' '.join(all_components)}; "
                  f"arches: {' '.join(arches)}")
    finally:
        if gpg_env is not None:
            gpg_env.__exit__(None, None, None)

    # ---------- Final report ----------
    print(f"Repository:    {out}")
    print(f"Suites:        {' '.join(suite_names)}")
    print(f"Pool layout:   "
          f"{'suite-scoped (pool/<suite>/<component>/)' if suite_pools else 'shared (pool/<component>/)'}")
    print(f"Added:         {totals['added']} package entries")
    if args.sign_debs:
        print(f"Debs signed:   {totals['signed']} "
              f"({totals['already_signed']} already signed, skipped)")
    if totals["skipped_same"]:
        print(f"Skipped (already present, same content):  {totals['skipped_same']}")
    if totals["skipped_missing"]:
        print(f"Skipped (missing deb):                    {totals['skipped_missing']}")
    if totals["skipped_collision"]:
        print(f"Skipped (pool collision, different hash): {totals['skipped_collision']}")


if __name__ == "__main__":
    main()

