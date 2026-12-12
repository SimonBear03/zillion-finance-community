# Zillion Finance (Community Edition)

This repository contains the standalone Finance source distribution, shared accounting engine, PostgreSQL migrations and local MCP adapter. See README.md for setup, validation and licensing. Maintain the common engine and migration checksums in sync with official Finance. The launcher command is zillion-finance-community.

Use a clean feature branch for significant changes. Inspect Git status before and after edits. Use synthetic Books for tests. Validate with cargo test --locked, then package the release and exercise community/test_mcp.py using the Python MCP SDK. Keep credentials, dumps, private records, build products and runtime state outside Git. Do not publish without maintainer approval. Report unverified behavior and pending release steps.

For durable decisions follow agent_notes/README.md. When working inside a workspace with a PKM memory bridge, follow that workspace's bridge and keep memory changes separate.
