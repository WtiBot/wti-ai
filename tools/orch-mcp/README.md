# Orchestrator MCP (Step 1)

Standalone Java 17 stdio discovery skeleton. From the repository root:

    gradle -p tools/orch-mcp clean test installDist
    tools/orch-mcp/build/install/orch-mcp/bin/orch-mcp

The process implements newline-delimited UTF-8 JSON-RPC, with MCP
`initialize` / `notifications/initialized`, `ping`, `tools/list` and
`tools/call`. It supports the 2025-06-18 and 2025-11-25 handshake revisions;
no HTTP or session resumption. Frames are limited to 16,384 UTF-16 code
units and JSON nesting to 24. Standard output is protocol only.

Only `orchestration_status` is registered. It reports an explicitly synthetic
mode, with no credentials, GitHub access, queue, Log or dispatcher. An
optional `repo` must exactly match a named WtiBot fixture scope; this is
not a grant. There is no path input, no command-line configuration, and no
access to secrets or even a token-path reader. Request IDs are correlation
metadata and are returned by JSON-RPC; do not put any secrets in them.

Future steps must separately implement enrollment-backed grants, a durable
lease store and receiver reconciliation, authenticated reads, and narrowly
typed writes. None are silently stubbed as listed tools. No merge, approve,
close, or push tool is registered. Do not install this into a live seat as
an operational MCP.

## Step 2a: local transactional store (not an MCP tool)

The internal Java store takes a trusted local database path plus typed board, stage,
and stage-run revision. Standalone server startup does not open the database.
For each mutation, SQLite `BEGIN IMMEDIATE` serializes claims before the
lease, immutable outbox intent, and keyed operation receipt commit together.
The store samples its host clock inside the transaction and persists a clock
high-water mark. Leases expire at the recorded deadline; renew/release must
match the current run, owner, invocation and generation. A real new run requires
a new stage-run revision and invocation. A takeover of the same run does not
change its invocation.

The same operation ID and payload replay the recorded answer; another payload
conflicts. Replayed lease data is historical, not a dispatch permit. SQLite lock
contention or an uncertain commit returns `RETRY`, with no lease; reconcile
with the identical operation ID and payload. The short SQLite busy timeout does
not prove the claimant acquired a lease. No dispatch, completion, callback,
provider reconciliation, worker start, or route registration is implemented.
Future adapters must validate the current generation and use the outbox's stable
invocation. The receiver needs independent durable deduplication or authoritative
reconciliation. The local SQLite transaction does not guarantee exactly-once dispatch.

Xerial SQLite JDBC is pinned at `3.55.0.0`; `verifySqliteJdbc` checks the Maven
Central JAR SHA-256 before tests and distribution script generation. This build adds
no runtime transitive artifacts for that driver. [Xerial release](https://github.com/xerial/sqlite-jdbc/releases/tag/3.55.0.0)
and [Maven Central coordinate](https://central.sonatype.com/artifact/org.xerial/sqlite-jdbc/3.55.0.0).
Use an operator-owned directory on local storage and restrict database path and
permissions before wiring an operational server; do not point tests at an existing
queue. Retention, migration compatibility, and stored intent lifecycle are later work.
