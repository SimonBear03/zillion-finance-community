"""Build a native Linux distribution archive from explicit inputs."""

import argparse
import gzip
import hashlib
import tomllib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parents[1]
COMMUNITY = ROOT / "community"


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def notices(out, env):
    tree = subprocess.check_output(
        [
            "cargo",
            "tree",
            "--locked",
            "--no-default-features",
            "--features",
            "community",
            "--edges",
            "normal,build",
            "--prefix",
            "none",
            "--format",
            "{p}",
        ],
        cwd=ROOT,
        env=env,
        text=True,
    )
    registry = Path(env.get("CARGO_HOME", Path.home() / ".cargo")) / "registry/src"
    packages = sorted(set(re.findall(r"^([\w-]+) v([\w.+-]+)", tree, re.M)))
    for name, version in packages:
        if name == "zillion-finance":
            continue
        key = name + "-" + version
        sources = list(registry.glob("*/" + key))
        if not sources:
            raise ValueError("Missing crate source: " + key)
        source = sources[0]
        folder = out / key
        folder.mkdir(parents=True)
        shutil.copy2(source / "Cargo.toml", folder / "Cargo.toml")
        for file in source.rglob("*"):
            if file.is_file() and (
                file.name.upper().startswith(
                    ("LICENSE", "LICENCE", "COPYING", "NOTICE", "COPYRIGHT")
                )
                or any(p.lower() == "licenses" for p in file.relative_to(source).parts)
            ):
                destination = folder / file.relative_to(source)
                destination.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(file, destination)

        if name in ("vsimd", "uuid-simd") and version == "0.8.0":
            # Both crate archives omit the root license at upstream d74c030.
            shutil.copy2(COMMUNITY / "notices/Nugine-simd-MIT.txt", folder / "LICENSE")
    sysroot = Path(
        subprocess.check_output(
            ["rustc", "--print", "sysroot"], cwd=ROOT, env=env, text=True
        ).strip()
    )
    std = sysroot / "share/doc/rust"
    rust_notices = out / "rust-standard-library"
    rust_notices.mkdir()
    shutil.copy2(std / "COPYRIGHT-library.html", rust_notices)
    shutil.copytree(std / "licenses", rust_notices / "licenses")


def source_tree(dest):
    # Engine source and all migration bytes are copied verbatim from this build.
    # The Community source projection omits host credentials, adapters and repository history.
    for name in [
        "Cargo.lock",
        "build.rs",
        "rust-toolchain.toml",
        "src/engine.rs",
        "src/store.rs",
        "src/catalog.rs",
        "src/community.rs",
        "src/mcp_stdio.rs",
        "src/bin/finance-community-mcp.rs",
        "src/bin/finance-migrate.rs",
        "deploy/runtime-grants.sql",
        "tests/contracts.rs",
        "tests/reconciliation-workspace.sql",
        "src/bin/finance-manifest.rs",
    ]:
        file = dest / name
        file.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(ROOT / name, file)
    (dest / "migrations").mkdir()
    for file in sorted((ROOT / "migrations").iterdir()):
        if (
            file.is_symlink()
            or not file.is_file()
            or not re.fullmatch(r"[0-9]{4}_[a-z0-9_]+[.]sql", file.name)
        ):
            raise ValueError("Unexpected migration directory entry: " + file.name)
        shutil.copy2(file, dest / "migrations" / file.name)
    # Private crate enables the hosted adapter by default; this tree builds only Community targets.
    manifest = (ROOT / "Cargo.toml").read_text()
    manifest = manifest.replace('default = ["hosted"]', 'default = ["community"]')
    manifest = re.sub(r"^hosted = .*\n", "", manifest, flags=re.M)
    manifest = re.sub(
        r'\[\[bin\]\]\nname = "finance-api".*?\n\n', "", manifest, flags=re.S
    )
    if "[lib]" not in manifest:
        manifest += '\n[lib]\npath = "src/engine.rs"\n'
    if "license = " not in manifest:
        manifest = manifest.replace(
            "publish = false",
            'publish = false\nlicense = "PolyForm-Noncommercial-1.0.0"',
        )
    manifest = re.sub(r"^jsonwebtoken = .*\n", "", manifest, flags=re.M)
    (dest / "Cargo.toml").write_text(manifest)
    # Prune the hosted JWT dependency from the copied lock without fetching upgrades.
    subprocess.run(
        ["cargo", "tree", "--offline", "--depth", "0"],
        cwd=dest, check=True, stdout=subprocess.DEVNULL,
    )
    locked = tomllib.loads((dest / "Cargo.lock").read_text())
    if any(pkg["name"] == "jsonwebtoken" for pkg in locked["package"]):
        raise ValueError("Hosted JWT dependency in Community lock")

    shutil.copy2(COMMUNITY / "LICENSE", dest / "LICENSE")
    for name in [
        "LICENSE",
        "README.md",
        "Dockerfile",
        "identity.sql",
        "postgres-entrypoint",
        "package.py",
        "zillion-finance-community",
        "test_mcp.py",
        "notices/Nugine-simd-MIT.txt",
    ]:
        file = dest / "community" / name
        file.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(COMMUNITY / name, file)


def public_member(info):
    if not (info.isdir() or info.isfile()):
        raise ValueError("Unexpected archive member: " + info.name)
    info.uid = info.gid = info.mtime = 0
    info.uname = info.gname = ""
    info.pax_headers = {}
    info.mode = 0o755 if info.isdir() or info.mode & 0o111 else 0o644
    return info


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    args = parser.parse_args()
    arch = {"x86_64":"amd64", "aarch64":"arm64"}.get(platform.machine())
    if platform.system() != "Linux" or not arch:
        parser.error("Build the archive on Linux x86_64 or aarch64")
    env = os.environ.copy()
    # Avoid embedding developer usernames, sibling repository names or toolchain paths
    # in Rust panic locations. Last matching remap wins, so map specific roots last.
    paths = [
        (Path.home(), "/build"),
        (ROOT, "/source"),
        (Path(env.get("CARGO_HOME", Path.home() / ".cargo")), "/cargo"),
        (Path(env.get("RUSTUP_HOME", Path.home() / ".rustup")), "/toolchain"),
    ]
    flags = [
        f"--remap-path-prefix={prefix}={public}"
        for private, public in paths
        for prefix in dict.fromkeys((private, private.resolve()))
    ]
    env["CARGO_ENCODED_RUSTFLAGS"] = "\x1f".join(flags)
    subprocess.run(
        [
            "cargo",
            "build",
            "--locked",
            "--release",
            "--no-default-features",
            "--features",
            "community",
            "--bin",
            "finance-community-mcp",
            "--bin",
            "finance-migrate",
            "--bin",
            "finance-manifest",
        ],
        env=env,
        cwd=ROOT,
        check=True,
    )
    target = Path(env.get("CARGO_TARGET_DIR", ROOT / "target")) / "release"
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp) / "zillion-finance-community"
        image = root / "image"
        image.mkdir(parents=True)
        for name in ["finance-community-mcp", "finance-migrate"]:
            shutil.copy2(target / name, image / name)
            subprocess.run(["strip", str(image / name)], check=True)
            binary = (image / name).read_bytes()
            if any(
                str(private.resolve()).encode() + b"/" in binary for private, _ in paths
            ):
                raise ValueError("Binary contains local home path: " + name)
        for name in ["Dockerfile", "identity.sql", "postgres-entrypoint"]:
            shutil.copy2(COMMUNITY / name, image / name)
        shutil.copy2(ROOT / "deploy/runtime-grants.sql", image)
        files = {f.name: digest(f) for f in sorted(image.iterdir())}
        build = hashlib.sha256(json.dumps(files, sort_keys=True).encode()).hexdigest()[
            :24
        ]
        catalog = subprocess.check_output([target / "finance-manifest"])
        (root / "finance-catalog.json").write_bytes(catalog)
        engine = hashlib.sha256()
        for file in sorted(
            [
                *ROOT.glob("migrations/*.sql"),
                *(
                    ROOT / "src" / name
                    for name in ("engine.rs", "store.rs", "catalog.rs")
                ),
                ROOT / "Cargo.lock",
            ]
        ):
            engine.update(
                file.relative_to(ROOT).as_posix().encode()
                + b"\0"
                + file.read_bytes()
                + b"\0"
            )
        (root / "release.json").write_text(
            json.dumps(
                {
                    "build": build,
                    "platform": "linux/" + arch,
                    "version": tomllib.loads((ROOT / "Cargo.toml").read_text())["package"]["version"],
                    "engine_sha256": engine.hexdigest(),
                    "files": files,
                    "catalog_sha256": hashlib.sha256(catalog).hexdigest(),
                },
                indent=2,
            )
            + "\n"
        )
        for name in ["LICENSE", "README.md", "zillion-finance-community"]:
            shutil.copy2(COMMUNITY / name, root / name)
        source_tree(root / "source")
        notices(root / "THIRD-PARTY", env)
        components = []
        for manifest in sorted(root.glob("THIRD-PARTY/*/Cargo.toml")):
            package = tomllib.loads(manifest.read_text())["package"]
            components.append({k: package.get(k) for k in ("name", "version", "license", "license-file")})
        (root / "crate-inventory.json").write_text(json.dumps(components, indent=2) + "\n")
        for path in root.rglob("*"):
            if path.is_symlink():
                raise ValueError("Unexpected symbolic link")
            if path.is_file() and any(str(prefix.resolve()).encode() + b"/" in path.read_bytes() for prefix, _ in paths):
                raise ValueError("Local path in " + path.name)
        args.archive.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.NamedTemporaryFile(dir=args.archive.parent) as candidate:
            with gzip.GzipFile(filename="", fileobj=candidate, mode="wb", mtime=0) as gz:
                with tarfile.open(fileobj=gz, mode="w") as tar:
                    tar.add(root, arcname=root.name, filter=public_member)
            candidate.flush()
            os.link(candidate.name, args.archive)
    with Path(str(args.archive) + ".sha256").open("x") as check:
        print(digest(args.archive), " " + args.archive.name, file=check)
    print(digest(args.archive), args.archive)


if __name__ == "__main__":
    main()
