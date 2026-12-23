# Four-host guest TLS measurement

The owner can use this alternative to measure TLS from a fresh diskless QEMU guest while the two-VM routed topology awaits a live lifecycle implementation. The host supplies four fixed byte streams. The guest validates the certificate for each exact hostname and issues one HTTPS HEAD at the root path. The guest has loopback only. The four relays run as the ordinary owner in one transient user systemd service. Each accepts bytes over its own private FIFO and connects to a single reviewed numeric IPv4 address on port 443.

On Tower, review the four candidate peer addresses in the private handoff and compare the package's SHA-256 with the handoff digest before using it. An ordinary local login with a working systemd user manager, QEMU x86 system emulation, iproute2, jq, getent and coreutils is required. Allow roughly 1 GiB guest RAM, 430 MB of temporary extraction space and 215 MB in the user runtime directory. Supply the current public WAN IPv4 from the router. Append additional globally numbered site prefixes if the site uses any. The runtime rejects reserved addresses, on-link and local prefixes and the WAN exclusion. It checks every pin against fresh host DNS and the same physical default gateway. A stale pin requires review and repackaging.

```bash
bash ./four-stream-probe.run --run "$ROUTER_WAN_IPV4"
```

For an offline payload check use `bash ./four-stream-probe.run --verify`. Success requires four TLS/HTTP statuses, failed guest IPv4 and IPv6 route lookups, a guest completion receipt, and retirement of the exact user unit and its runtime directory. The package needs no root privileges, libvirt access, host firewall edits, signed URLs or registration token. The only network-dependent operations are host name resolution and the four outbound TCP connections. Expected HTTP refusals such as 403 and 404 still demonstrate TLS reachability.

This cutover trusts the owner, the fixed relay code, guest media and host routing. Shared hosting can put more than one hostname on a pinned IP. The immutable client fixes the HTTPS name, validates it and follows zero redirects. This measurement does not qualify the two-VM Squid/TAP path, prove hairpin behavior of a router, or establish reachability of session-specific Actions control/log endpoints. Keep live runner registration gated on the separate network proof.

The downloadable file appends a hash-pinned tar to the shell template. It contains the kernel and base initramfs from the prior isolated lab, the Ubuntu BusyBox binary, a second initramfs containing the guest init and public Mozilla CA roots from the verified Ubuntu ca-certificates package, the four candidate pins and the Bash helpers. The outer handoff hash authenticates the complete file once obtained independently.
