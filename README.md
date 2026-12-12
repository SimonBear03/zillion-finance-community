# Zillion Finance (Community Edition)

> Easy enough for ordinary people to track. Professional enough for a CPA to trust.

Zillion Finance is a personal double-entry ledger you can use through an AI agent. The Community Edition runs the Finance engine, PostgreSQL and a local MCP server on your computer. One owner can manage multiple Books. There is no web interface or Zillion account requirement.

**Version 2.1.1** · [Install and connect](community/README.md) · [Release notes](CHANGELOG.md) · [Architecture](docs/architecture.md) · [PolyForm Noncommercial 1.0.0](LICENSE)

## What can I ask my agent?

- “Show my dining expenses this month and compare them with my budget.”
- “Check whether this statement and my wallet history refer to the same payment. Show the evidence before linking them.”
- “List purchases awaiting settlement, then show which accounts still need reconciliation.”

Finance keeps journal entries, revisions, statement references and reconciliation decisions in your database. Your agent can resume a saved plan. Transfers and possible refunds still need evidence. You choose which clients can write.

## Try it on Linux amd64

Use a local Docker Engine, Python 3.9+ and a client that launches MCP tools over stdio. Download the **Linux amd64 application archive** and its matching checksum from the release. The GitHub source archive requires a build. Verify the checksum against the published release notes before extracting.

```sh
sha256sum -c zillion-finance-community-2.1.1-linux-amd64.tar.gz.sha256
tar -xzf zillion-finance-community-2.1.1-linux-amd64.tar.gz
cd zillion-finance-community
python3 zillion-finance-community init
python3 zillion-finance-community doctor
python3 zillion-finance-community connect --read-only
```

Add the printed configuration to your client, reconnect, and ask your agent to read the Finance guide and list your Books. Follow the [first purchase example](community/README.md#try-a-synthetic-purchase) in a separate demo installation before granting write access to your personal Books.

## Privacy and recovery

The container uses a named volume and has no published network port. Read-only agents can see every Book in their installation. Cloud-backed clients may send information to a model provider. Keep Docker access private and [test your backup](community/README.md#back-up-and-recover) before an upgrade.

## Build and contribute

See [CONTRIBUTING.md](CONTRIBUTING.md) for builds and synthetic tests and [SECURITY.md](SECURITY.md) for private reporting. The Community Edition is source-available under [PolyForm Noncommercial 1.0.0](LICENSE). Third-party components retain their own licenses.
