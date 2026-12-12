"""Check a locally built application archive against this Community source tree."""
import argparse
import hashlib
import json
from pathlib import Path, PurePosixPath
import platform
import runpy
import tarfile
import tempfile
import tomllib

ROOT = Path(__file__).resolve().parents[1]
PRODUCT = "zillion-finance-community"


def require(ok, message):
    if not ok:
        raise ValueError(message)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def verify(archive):
    version = tomllib.loads((ROOT / "Cargo.toml").read_text())["package"]["version"]
    arch = {"x86_64": "amd64", "aarch64": "arm64"}[platform.machine()]
    require(archive.name == f"{PRODUCT}-{version}-linux-{arch}.tar.gz", "Unexpected archive name")
    checksum = digest(archive.read_bytes())
    expected = Path(str(archive) + ".sha256").read_text()
    require(expected == f"{checksum}  {archive.name}\n", "Archive checksum mismatch")
    files = {}
    seen = set()
    with tarfile.open(archive) as tar:
        for member in tar:
            path = PurePosixPath(member.name)
            require(path.parts and path.parts[0] == PRODUCT and ".." not in path.parts
                    and path.as_posix() == member.name and path not in seen
                    and (member.isdir() or member.isfile()), "Unexpected archive path")
            seen.add(path)
            require(not any((member.uid, member.gid, member.uname, member.gname, member.mtime))
                    and member.mode in (0o644, 0o755), "Unexpected archive metadata")
            if member.isfile():
                key = path.relative_to(PRODUCT).as_posix()
                files[key] = tar.extractfile(member).read()
                if key in (PRODUCT, "image/finance-community-mcp", "image/finance-migrate",
                           "image/postgres-entrypoint"):
                    require(member.mode == 0o755, "Missing executable permission")
    with tempfile.TemporaryDirectory() as tmp:
        tree = Path(tmp)
        runpy.run_path(str(ROOT / "community/package.py"))["source_tree"](tree)
        source = {p.relative_to(tree).as_posix(): p.read_bytes()
                  for p in tree.rglob("*") if p.is_file()}
        require({k[7:]: v for k, v in files.items() if k.startswith("source/")} == source,
                "Packaged source differs from projection")
        for key, value in source.items():
            require(value == (ROOT / key).read_bytes(), "Source mismatch in " + key)
    for key in ("README.md", "LICENSE", PRODUCT):
        require(files[key] == source["community/" + key], "Distribution mismatch in " + key)
    require(files["LICENSE"] == source["LICENSE"], "License mismatch")
    meta = json.loads(files["release.json"])
    require(meta["platform"] == "linux/" + arch and meta["version"] == version, "Wrong platform or version")
    images = {k[6:]: digest(v) for k, v in files.items() if k.startswith("image/")}
    require(images == meta["files"] and set(images) == {
        "finance-community-mcp", "finance-migrate", "postgres-entrypoint", "Dockerfile",
        "runtime-grants.sql", "identity.sql"}, "Image inventory mismatch")
    require(meta["build"] == digest(json.dumps(images, sort_keys=True).encode())[:24], "Build mismatch")
    for name in ("Dockerfile", "postgres-entrypoint", "identity.sql", "runtime-grants.sql"):
        directory = "deploy/" if name == "runtime-grants.sql" else "community/"
        require(files["image/" + name] == source[directory + name], "Image source mismatch")
    require(digest(files["finance-catalog.json"]) == meta["catalog_sha256"], "Catalog mismatch")
    engine = hashlib.sha256()
    for name in sorted(source):
        if name.startswith("migrations/") or name in ("src/engine.rs", "src/store.rs", "src/catalog.rs", "Cargo.lock"):
            engine.update(name.encode() + b"\0" + source[name] + b"\0")
    require(engine.hexdigest() == meta["engine_sha256"], "Engine checksum mismatch")
    components = []
    for name in sorted(files):
        path = PurePosixPath(name)
        if len(path.parts) == 3 and path.parts[0] == "THIRD-PARTY" and path.name == "Cargo.toml":
            package = tomllib.loads(files[name].decode())["package"]
            components.append({k: package.get(k) for k in ("name", "version", "license", "license-file")})
            require(any(k.startswith(str(path.parent) + "/") and k != name for k in files),
                    "Missing notice material for " + package["name"])
    require(components and components == json.loads(files["crate-inventory.json"]), "Crate inventory mismatch")
    require("THIRD-PARTY/rust-standard-library/COPYRIGHT-library.html" in files, "Missing Rust notices")
    require({k for k in files if "/" not in k} == {
        PRODUCT, "LICENSE", "README.md", "release.json", "finance-catalog.json", "crate-inventory.json"
    } and all("/" not in k or k.startswith(("image/", "source/", "THIRD-PARTY/")) for k in files),
            "Unexpected distribution file")
    print(f"Verified {archive.name}, {len(source)} source files and {len(components)} crate notice sets")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    verify(parser.parse_args().archive)
