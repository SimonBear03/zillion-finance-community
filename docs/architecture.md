# Community Edition architecture

English | [中文](architecture.zh.md)

The local MCP process resolves the installation owner from PostgreSQL. The common Finance catalog supplies the tool definitions, and the shared store checks ownership before invoking the accounting operations. The official service uses its own Account and Gateway adapter with the same engine and migration chain.

The launcher starts a private Docker container and invokes the MCP server over standard input and output. A named volume holds the database. The repository and extracted archive use the name zillion-finance-community. The launcher is zillion-finance-community. Instance state lives under ~/.zillion-finance-community/.

In 2.1.1, reconciliation groups show signed minor units, source, account and date range. Exception counts belong to each plan and can overlap across plans. Related movements suggest possible refunds or transfers. They never authorize a new posting. Verification includes active allocation links and counts repeated identities by distinct source row. A repeated identity with multiple linked entries can represent a legitimate split and needs review.
