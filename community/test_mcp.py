"""Exercise an extracted Community build with the Python MCP SDK and disposable Docker volumes."""

import asyncio
from contextlib import asynccontextmanager
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import uuid
from mcp import ClientSession, StdioServerParameters, types
from mcp.client.stdio import stdio_client

LAUNCH = Path(sys.argv[1]).resolve()
INSTANCES = ["review-" + uuid.uuid4().hex for _ in range(2)]
ENV = os.environ.copy()


def cli(instance, *args, **kwargs):
    return subprocess.check_output(
        [sys.executable, str(LAUNCH), "--instance", instance, *args],
        env=ENV,
        text=True,
        **kwargs,
    )


@asynccontextmanager
async def agent(instance, *flags):
    config = json.loads(cli(instance, "connect", *flags))["mcpServers"]["zillion-finance-community"]
    async with stdio_client(StdioServerParameters(**config, env=ENV)) as (
        reader,
        writer,
    ):
        async with ClientSession(reader, writer) as session:
            info = await session.initialize()
            assert info.server_info.name == "zillion-finance-community"
            yield session


async def call(client, name, args, key=None, error=None):
    data = dict(args)
    if key:
        data["idempotency_key"] = key
    result = await client.call_tool("finance_" + name.replace(".", "_"), data)
    value = json.loads(result.content[0].text)
    assert bool(result.is_error) == bool(error), (name, value)
    if error:
        assert value["error"] == error, (name, value)
    return value


async def run(folder):
    assert LAUNCH.name == LAUNCH.parent.name == "zillion-finance-community"
    assert (LAUNCH.parent / "image/finance-community-mcp").is_file()
    assert {f.name for f in LAUNCH.parent.glob("zillion-finance-*")} == {LAUNCH.name}
    instance, restored = INSTANCES
    cli(instance, "init")
    cli(instance, "init")
    assert json.loads(cli(instance, "doctor"))["mcp"] == "ready"
    async with agent(instance, "--read-only") as reader:
        assert (await call(reader, "guide.get", {}))["guide"]
        assert all(t.annotations.read_only_hint for t in (await reader.list_tools()).tools)
        await call(reader, "books.open_default", {"currency":"CNY","timezone":"UTC"}, "denied", "read_only")
    async with agent(instance) as c:
        tools = {}
        cursor = None
        while True:
            page = await c.list_tools(
                params=types.PaginatedRequestParams(cursor=cursor)
            )
            tools.update({t.name: t.input_schema for t in page.tools})
            cursor = page.next_cursor
            if cursor is None:
                break
        manifest = json.loads((LAUNCH.parent / "finance-catalog.json").read_text())
        assert set(tools) == {op["mcp_name"] for op in manifest["operations"]}
        for op in manifest["operations"]:
            schema = tools[op["mcp_name"]]
            if op["effect"] == "write":
                schema["properties"].pop("idempotency_key")
                schema["properties"].pop("recover_receipt")
                schema["required"].remove("idempotency_key")
            assert schema == op["input_schema"], op["id"]
        assert "recover_receipt" in (await call(c, "guide.get", {}))["guide"]
        info = {"currency": "CNY", "timezone": "UTC"}
        b = (await call(c, "books.open_default", info, "first"))["book_id"]
        book = {"book_id": b}
        assert (await call(c, "books.open_default", info, "first"))["book_id"] == b
        state = json.loads(
            (
                Path(ENV["HOME"])
                / ".zillion-finance-community"
                / instance
                / "installation.json"
            ).read_text()
        )
        container = state["container"]
        config = json.loads(subprocess.check_output(
            ["docker", "inspect", container], env=ENV, text=True
        ))[0]
        assert config["HostConfig"]["NetworkMode"] == "none"
        assert not config["HostConfig"]["PortBindings"]
        assert [(m["Type"], m.get("Name")) for m in config["Mounts"]] == [
            ("volume", state["volume"])
        ]
        fixture = LAUNCH.parent / "source/tests/reconciliation-workspace.sql"
        # The SQL fixture uses the hosted test role name. Run under the equivalent
        # Community runtime role and roll back every synthetic row.
        sql = fixture.read_text().replace("SET ROLE finance_app;", "SET ROLE finance_community;")
        subprocess.run(
            ["docker", "exec", "-i", "-u", "postgres", container,
             "psql", "-Xq", "-v", "ON_ERROR_STOP=1", "-d", "finance"],
            input="BEGIN;\n" + sql + "\nROLLBACK;\n", env=ENV, text=True, check=True,
        )
        foreign = subprocess.check_output(
            [
                "docker",
                "exec",
                "-u",
                "postgres",
                state["container"],
                "psql",
                "-XAtq",
                "-d",
                "finance",
                "-c",
                """SELECT finance_apply('org:community','acct:other','books.create','{"name":"Foreign","currency":"CNY","timezone":"UTC"}')->>'book_id'""",
            ],
            env=ENV,
            text=True,
        ).strip()
        await call(
            c, "accounts.list", {"book_id": foreign}, error="not_found_or_denied"
        )
        a = (
            await call(
                c,
                "accounts.create",
                book
                | {"name": "Test card", "account_kind": "credit", "currency": "CNY"},
                "acct",
            )
        )["account_id"]
        args = book | {
            "kind": "expense",
            "account_id": a,
            "date": "2025-01-02",
            "amount_minor": 1234,
            "category": "Groceries",
        }
        await call(c, "entries.record", args, error="invalid_arguments")
        post = await call(c, "entries.record", args, "first-purchase")
        await call(
            c,
            "entries.record",
            args | {"amount_minor": 1235},
            "first-purchase",
            error="contract_conflict",
        )
        stmt = book | {
            "source_label": "Synthetic January statement",
            "account_id": a,
            "rows": [
                {
                    "source_ref": "synthetic-1",
                    "date": "2025-01-02",
                    "amount_minor": -1234,
                    "memo": "Test merchant",
                }
            ],
        }
        row = (await call(c, "statements.preview", stmt, "stage"))["rows"][0]
        await call(
            c,
            "statements.commit",
            book | {"row_id": row["row_id"], "entry_id": post["entry_id"]},
            "match",
        )
        trial = await call(c, "reports.trial_balance", book | {"date": "2025-01-31"})
        assert trial["debit_minor"] == trial["credit_minor"] == "1234"
    cli(instance, "stop")

    async def verify(name):
        async with agent(name) as c:
            recovered = await call(
                c, "entries.record", args | {"recover_receipt": True}, "first-purchase"
            )
            assert recovered == {"receipt_found": True, "result": post}
            assert len((await call(c, "entries.list", book))["entries"]) == 1
            journal = await call(
                c, "entries.journal", book | {"entry_id": post["entry_id"]}
            )
            assert "Synthetic January statement" in [
                v["label"] for v in journal["sources"]
            ]
            assert (
                await call(c, "reports.trial_balance", book | {"date": "2025-01-31"})
                == trial
            )

    await verify(instance)
    dump = folder / "backup.dump"
    cli(instance, "backup", str(dump))
    corrupt = folder / "invalid.dump"
    corrupt.write_bytes(b"synthetic invalid archive")
    for destination, backup in [(instance, dump), (restored, corrupt)]:
        try:
            cli(destination, "restore", str(backup), stderr=subprocess.DEVNULL)
        except subprocess.CalledProcessError:
            pass
        else:
            raise AssertionError("Expected restore refusal")
    assert not (
        folder / ".zillion-finance-community" / restored / "installation.json"
    ).exists()
    cli(restored, "restore", str(dump))
    await verify(restored)
    cli(instance, "upgrade")
    await verify(instance)
    print(
        f"Passed: {len(tools)} shared tool schemas, owner isolation, replay, source match, restart, restore and upgrade."
    )


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        folder = Path(tmp)
        # Preserve the developer's Docker context when isolating the launcher home.
        ENV["DOCKER_CONFIG"] = os.environ.get(
            "DOCKER_CONFIG", str(Path.home() / ".docker")
        )
        ENV["HOME"] = tmp
        try:
            asyncio.run(run(folder))
        finally:
            for name in INSTANCES:
                for kind, remove in [
                    ("container", ["rm", "-f"]),
                    ("volume", ["volume", "rm"]),
                ]:
                    ids = subprocess.check_output(
                        [
                            "docker",
                            kind,
                            "ls",
                            *(["-a"] if kind == "container" else []),
                            "-q",
                            "--filter",
                            "label=org.zillion.finance.community=" + name,
                        ],
                        env=ENV,
                        text=True,
                    ).split()
                    if ids:
                        subprocess.run(
                            ["docker", *remove, *ids],
                            env=ENV,
                            check=True,
                            stdout=subprocess.DEVNULL,
                        )
