# Four-host guest TLS measurement

Use the two small Bash scripts from the same source revision, `four-streams-local.sh` and `four-streams.sh`, side by side. Keep the existing `four-stream-probe.run` on Tower. From the scripts’ directory, with the router's current public IPv4 in `ROUTER_WAN_IPV4`, run as the ordinary owner:

```bash
bash ./four-streams-local.sh "$HOME/four-stream-probe.run" --run "$ROUTER_WAN_IPV4"
```

Append any additional globally numbered site IPv4 prefixes in canonical CIDR form. To verify the package and extract its required members offline, replace `--run "$ROUTER_WAN_IPV4"` with `--verify`. Both commands use private temporary space. Allow about 430 MB for assembly, 215 MB in the user runtime directory, and 1 GiB of guest RAM. The run requires an active systemd user manager, QEMU x86 system emulation, iproute2, jq, getent, tar and coreutils.

The assembler accepts the exact 213822593-byte v1 package with SHA-256 `2507d8dfacbd1f7c34e890c08c93d1e972c0e525a6fb0ba2d7cc50670ce660fa`. It verifies a private copy before extracting the kernel, initramfs, client overlay, BusyBox and probe policy. The new launcher controls the run. Guest code and public CA roots come from the verified media.

The host resolver supplies one IPv4 answer set each for `github.com`, `api.github.com`, `codeload.github.com` and `results-receiver.actions.githubusercontent.com`. Every distinct answer must be canonical, public under the probe policy, outside the router WAN/site/local exclusions, and routed via the same physical default interface and gateway. A single unsafe alternate stops the entire probe. After all checks, one numeric address per name is frozen for this invocation and printed as a `PIN` line. Relays use only those four addresses on TCP 443. A later invocation can accept a new safe answer set.

The trusted host resolver chooses where TCP connects. An incorrect public answer can receive a TLS ClientHello. The zero-NIC guest validates the original hostname and CA chain before sending its credential-free HTTPS HEAD request. It follows zero redirects. A route change after preflight or an unresponsive selected peer can still make the measurement fail. This diagnostic covers four fixed names. Runner control, dynamic log endpoints and the two-VM routed topology require separate evidence.

## Acceptance

A successful run exits zero and prints four `PIN` lines, guest IPv4/IPv6 route denial, four `PASS ... TLS=verified HTTP=...` lines, the fresh-VM receipt, and `RETIRED ... unit_absent=1 directory_absent=1`. HTTP 401, 403, 404 or 405 can demonstrate TLS reachability. A hold followed by retirement is a clean failure.

The offline entry-point regression runs with `bash ./test-four-streams-local.sh "$HOME/four-stream-probe.run"` on Linux with unprivileged user namespaces and bubblewrap. It substitutes resolver, route, systemd and QEMU commands in an empty network namespace.
