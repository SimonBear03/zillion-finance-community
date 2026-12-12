# Reporting a security or privacy problem

Use the repository’s private vulnerability reporting channel under Security when enabled. If unavailable, ask the maintainer for a private contact without disclosing the issue publicly. Include the version, operating system, affected component and a synthetic reproduction.

Keep personal statements, database dumps, installation metadata, credentials and raw agent transcripts out of reports. Replace names, amounts and transaction references with invented examples.

## Local access

The launcher trusts the operating system user and local Docker daemon. Each connected agent can see the installation’s Books. Use read-only mode for reporting and a separate instance for tests. Only restore backups you trust. Keep an independent protected backup and verify it regularly. Never expose the database or forward stdio to an untrusted network.
