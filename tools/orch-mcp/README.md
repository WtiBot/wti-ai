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
