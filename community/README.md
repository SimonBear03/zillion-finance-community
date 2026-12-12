# Zillion Finance (Community Edition) 2.1.1

Easy enough for ordinary people to track. Professional enough for a CPA to trust.

Run the Finance double-entry engine and PostgreSQL 16 on your computer. A local agent talks to Finance through MCP over standard input and output (stdio). One owner can keep multiple Books. No Zillion account, web server or separate database setup is required.

## Before you start

Use Linux amd64 with Python 3.9 or newer, Docker Engine and a local Docker context. Your user must be able to run Docker. The first setup downloads a pinned PostgreSQL image. A client that only accepts a remote MCP URL cannot launch this server.

Check the Docker engine platform with `docker version --format '{{.Server.Os}}/{{.Server.Arch}}'`. Use a release asset for that platform. These instructions use linux/amd64. Native arm64 builds require separate testing. Docker Desktop on macOS and Windows has not been verified.

## Install the packaged application

Download the archive and its matching .sha256 file from the release. Compare the checksum with the release notes. From the download directory run the commands below. Stop if the checksum fails. Use a new directory for each version and keep it in place while your agent uses it.

```sh
sha256sum -c zillion-finance-community-2.1.1-linux-amd64.tar.gz.sha256
mkdir -p "$HOME/finance/2.1.1"
tar -xzf zillion-finance-community-2.1.1-linux-amd64.tar.gz -C "$HOME/finance/2.1.1"
cd "$HOME/finance/2.1.1/zillion-finance-community"
python3 zillion-finance-community init
python3 zillion-finance-community doctor
python3 zillion-finance-community connect --read-only
```

The doctor command starts the container, checks the installed build and verifies the database schema and MCP handshake. Look for `ready` in both results. The connect command prints configuration. It does not register the server for you.

## Connect an agent

1. Open the local MCP settings of a stdio-capable client. Merge the printed `zillion-finance-community` entry into its `mcpServers` object or copy the command and arguments into the corresponding fields. Preserve existing servers.
2. Reconnect the client. Ask it to read `finance_guide_get` and list Books with `finance_books_list`. A new installation can have an empty list.
3. For a write-enabled agent run `python3 zillion-finance-community connect`, replace the server entry and reconnect. Read-only sessions reject write tools. They can still see all Books belonging to this installation.

For Codex CLI, run this from the extracted directory as an alternative to editing JSON.

```sh
codex mcp add zillion-finance-community -- python3 "$PWD/zillion-finance-community" mcp --read-only
```

Keep the client on the same Docker context. Anyone with access to your Docker daemon or OS account can start a full session. A cloud-backed agent can send financial information to its model provider.

## Try a synthetic purchase

Use a fresh demo instance to keep sample transactions separate. Run `python3 zillion-finance-community --instance demo init`, then `python3 zillion-finance-community --instance demo connect`. Use that configuration in a separate client profile. Give a write-enabled agent this instruction.

> Open my default Book in SGD with timezone Asia/Singapore. Create a cash account named Demo Wallet if it does not exist. Record one SGD 35.00 dinner on 2025-01-02 under Dining, paid from Demo Wallet. Show the journal, then check the trial balance on that date.

On an otherwise empty Book, expect SGD 35.00 debited to expense and SGD 35.00 credited to cash. The wallet will show a negative balance because this example starts without funding. A balanced journal does not establish the actual opening balance.

Each intended write needs a stable `idempotency_key`. After an interruption, call the same tool with identical arguments and key plus `recover_receipt=true`. A missing receipt alone does not prove failure. Retry the original request with its original key. For statement imports, preserve each source reference, review ambiguous payments and refresh stale proposals. Never identify a payment by date and amount alone.

## Back up and recover

The database lives in a named Docker volume. The installation pointer and automatic upgrade backups live under `~/.zillion-finance-community/personal/` by default. The 2.1.1 installation does not import development preview data automatically.

Use a new backup filename. The dump contains private financial data. Store a protected copy off the machine. Restore only a trusted Community dump into a fresh instance.

```sh
python3 zillion-finance-community backup personal.dump
python3 zillion-finance-community --instance recovered restore personal.dump
python3 zillion-finance-community --instance recovered doctor
python3 zillion-finance-community --instance recovered connect --read-only
```

Compare Book IDs, balances and recent entries before switching clients. Restored instances are independent copies. Keep only one writable copy in use.

## Upgrade, troubleshoot or stop

- **Upgrade** — Pause agent writes and take a backup. Extract the new version separately. From its directory run `python3 zillion-finance-community upgrade`, then `doctor` and `connect`. Update the client path. The launcher temporarily blocks the old installation, restores into a new volume and checks owner identity and trial balances before switching. It retains the previous stopped container and volume.
- **Setup failed** — Check Docker is running locally, the base image is accessible and disk space is available. Retry `init` with the same version. If the build differs, use the matching launcher or upgrade.
- **Upgrade interrupted** — Pause clients. Run `doctor` with the new launcher. If the previous build is still selected, retry `upgrade`. If recovery is needed, restore the last trusted backup to a new instance and inspect it first.
- **Disconnect and remove the application** — Remove the MCP configuration, close agent sessions, back up and run `python3 zillion-finance-community stop`. You can remove the extracted application directory after moving backups elsewhere. Keep the named volume, stopped container and installation pointer for reuse. Re-extract the same version and run `init` to reconnect. Avoid Docker pruning while retaining data.

## Source and license

The binary archive includes source under `source/`, the operation catalog, `release.json`, a crate inventory and third-party notices. To rebuild from source use a native Linux build host, the pinned Rust toolchain with rust-docs, Python 3.11+ and binutils. Run `python3 community/package.py /path/to/new-archive.tar.gz` from the source root.

Zillion-owned components are source-available under [PolyForm Noncommercial 1.0.0](LICENSE). Read the license for permitted uses and conditions. Third-party components and the Docker base image retain their own licenses.
