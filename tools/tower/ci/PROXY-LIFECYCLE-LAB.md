# Diskless four-endpoint lifecycle lab

Run from a reviewed checkout as an ordinary user on amd64 Linux with QEMU system x86, Bash, util-linux and coreutils. Supply the independently reviewed SHA-256 values for the kernel and initramfs delivered with the patch. Use the same pair for both commands.

```bash
tools/tower/ci/boot-proxy-lab.sh --run "$KERNEL" "$KERNEL_SHA256" "$INITRD" "$INITRD_SHA256"
tools/tower/ci/boot-proxy-lab.sh --test "$KERNEL" "$KERNEL_SHA256" "$INITRD" "$INITRD_SHA256"
```

The launcher hashes private copies and starts one bounded, unprivileged TCG process with zero NIC backends, no disks and no management listener. Each invocation requires a fresh nonce in the guest's serial result. The emulator exits on guest poweroff. The outer shell cleans up its private media copies on ordinary exit, INT or TERM. Abrupt host power loss or a SIGKILL of the outer shell may leave those copies for ordinary temporary-directory cleanup.

Inside the appliance, `proxy-lab-run.sh --run` starts a private PID, mount and network namespace hierarchy. The parent kernel owns the hierarchy through the unshare supervisor. Named network namespaces reside only on a private tmpfs. An early hold checks the lab boot marker and parent interfaces before creating a controller. The controller creates all endpoints down, installs the published bridge, routed-tap and proxy policies, verifies them, and enables its own forwarding before starting Squid and the origin. The four approved hostnames use the existing renderer and fixture pins. Only the synthetic origin owns those addresses in the lab; the transit subnet and denial canary use RFC 5737 space. No DNS lookup, public GitHub connection, TLS trust override or job registration occurs.

The origin returns a per-trial marker inside each permitted CONNECT tunnel. The test requires that marker for all four roles, an HTTP 403 for an unlisted name, and failure of a direct canary connection. On completion the supervisor lowers the transit and client links; PID namespace retirement releases the processes and the private mount and network hierarchies. This also disposes of partial rules and conntrack state. No host-global deletion by a guessed device name or PID is needed.

The fault matrix injects both exit 71 and real TERM at preflight, namespace creation, link creation, each of the three firewall stages, forwarding, service startup and the completed probe. It also kills the unshare supervisor externally with SIGKILL while the endpoints are running. The test compares the parent links, routes, nftables rules, namespace mounts and forwarding state, checks recorded namespace IDs against surviving processes, and verifies a separate paused emulator and unaddressed bridge across these runs.

The endpoint machines in this lab are Linux namespaces connected by veth inside QEMU. This proves guarded lifecycle and rollback on a real kernel. Live Tower TAP attachment, libvirt ownership, guest certificate validation over the physical uplink and host firewall reload behavior require separate validation. Retain the existing Tower hold and its read-only inventory.
