# Contributing

Use synthetic data for examples, fixtures and issue reports. Describe the expected behavior, the observed behavior and a minimal reproduction. Discuss changes to accounting semantics or database migrations before implementation. Keep existing migrations immutable. Include regression tests for any change affecting money, ownership, replay or recovery.

## Local verification

Use a native Linux host with Rust via rustup, Python 3.11+, binutils, Node.js, Docker and a local Docker context. The repository pins the Rust toolchain. The documentation component supplies redistribution notices.

```sh
rustup show
rustup component add rust-docs
cargo fmt --check
cargo test --locked
node tools/governance/verify_agent_notes.mjs
node tools/governance/verify_bilingual_docs.mjs
```

## Exercise the packaged application

From a clean checkout on Linux amd64, use a new directory for each build. Review code before running it with Docker privileges.

```sh
work=$(mktemp -d)
archive="$work/zillion-finance-community-2.1.1-linux-amd64.tar.gz"
python3 community/package.py "$archive"
python3 tools/verify_release.py "$archive"
tar -xzf "$archive" -C "$work"
python3 -m venv "$work/venv"
"$work/venv/bin/pip" install 'mcp==2.3.0'
"$work/venv/bin/python" community/test_mcp.py "$work/zillion-finance-community/zillion-finance-community"
```

The test creates disposable instances and checks MCP discovery, isolation, reconciliation, retry, restart, backup, restore and upgrade. The verification workflow uses a native runner per architecture. A maintainer can collect tested archives with a manual workflow run. Publishing requires a separate review.

Read [LICENSE](LICENSE) before contributing. Submit only material you have the right to share, and identify any third-party code and applicable terms.
