"""Find or download zimcheck (openZIM zim-tools) and kiwix-serve (kiwix-tools).

Lookup order for each tool: the ZIMCHECK / KIWIX_SERVE environment variable,
then PATH, then ZIM_TOOLS_DIR (default tests/zim/.tools). fetch() downloads the
pinned release archives from download.openzim.org and download.kiwix.org,
checks their MD5 against the published .md5 file, and keeps only the one
binary. Homebrew has no kiwix-tools formula, so this is the macOS install path.
Standard library only.
"""
import hashlib
import os
import platform
import shutil
import sys
import tarfile
import tempfile
import urllib.request
from pathlib import Path

TOOLS_DIR = Path(os.environ.get("ZIM_TOOLS_DIR") or Path(__file__).resolve().parent / ".tools")

TOOLS = {
    "zimcheck": ("ZIMCHECK", "https://download.openzim.org/release/zim-tools/zim-tools_{plat}-3.8.0.tar.gz"),
    "kiwix-serve": ("KIWIX_SERVE", "https://download.kiwix.org/release/kiwix-tools/kiwix-tools_{plat}-3.8.2.tar.gz"),
}


def _plat() -> str:
    system = {"Darwin": "macos", "Linux": "linux"}.get(platform.system())
    machine = {"arm64": "arm64", "aarch64": "aarch64", "x86_64": "x86_64", "AMD64": "x86_64"}.get(platform.machine())
    if not system or not machine:
        raise SystemExit(f"no prebuilt zim tools for {platform.system()} {platform.machine()}")
    if system == "linux" and machine == "arm64":
        machine = "aarch64"
    return f"{system}-{machine}"


def find(name: str) -> Path | None:
    env, _ = TOOLS[name]
    if os.environ.get(env):
        return Path(os.environ[env])
    if shutil.which(name):
        return Path(shutil.which(name))
    p = TOOLS_DIR / name
    return p if p.is_file() and os.access(p, os.X_OK) else None


def fetch(name: str) -> Path:
    _, url_t = TOOLS[name]
    url = url_t.format(plat=_plat())
    TOOLS_DIR.mkdir(parents=True, exist_ok=True)
    print(f"zimtools: downloading {url}", flush=True)
    with tempfile.TemporaryDirectory() as tmp:
        arc = Path(tmp) / "a.tar.gz"
        urllib.request.urlretrieve(url, arc)
        want = urllib.request.urlopen(url + ".md5").read().decode().split()[0]
        got = hashlib.md5(arc.read_bytes()).hexdigest()
        if got != want:
            raise SystemExit(f"zimtools: MD5 mismatch for {url}: {got} != {want}")
        with tarfile.open(arc) as t:
            member = next((m for m in t.getmembers() if m.isfile() and Path(m.name).name == name), None)
            if member is None:
                raise SystemExit(f"zimtools: {name} not in {url}")
            src = t.extractfile(member)
            dst = TOOLS_DIR / name
            dst.write_bytes(src.read())
            dst.chmod(0o755)
    print(f"zimtools: installed {dst}", flush=True)
    return dst


def get(name: str, allow_fetch: bool) -> Path | None:
    p = find(name)
    if p is None and allow_fetch:
        p = fetch(name)
    return p


if __name__ == "__main__":
    # python3 tests/zim/zimtools.py fetch   -> download both tools
    for n in TOOLS:
        p = get(n, allow_fetch=sys.argv[1:] == ["fetch"])
        print(f"{n}: {p or 'not found (run: python3 tests/zim/zimtools.py fetch)'}")
