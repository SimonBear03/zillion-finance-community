# Release notes

## 2.1.1

First standalone Community Edition distribution. The version follows the shared Finance engine.

- Personal Books with double-entry journals, categories, tags, budgets, assets and multi-currency records.
- Resumable statement reconciliation with group totals, review prompts for related movements and split-aware verification.
- 135 MCP operations in a full session and a restricted read-only connection for reporting.
- Local PostgreSQL storage, installation diagnostics, backup, restore and upgrade checks.

### Installing

Use the [packaged installation guide](community/README.md). The initial release targets Linux amd64. Native arm64, macOS and Windows require separate verification. A local stdio client is required. The initial Docker build downloads the pinned PostgreSQL image.

### Upgrading and limitations

Earlier development previews use a separate installation namespace. Keep any preview data and its original launcher. This release does not migrate those installations. Each Community installation has one owner and no remote authentication service. Review agent permissions before connecting personal Books.
