# Four-host routed-tap review

A third, dedicated Ethernet tap connects the disposable proxy to the host IP router. The trial guest has only its existing isolated link to Squid. The host guards the transit tap independently of the proxy. A compromised proxy could still use another service on a shared approved IPv4 address and port. The hostname restriction relies on the reviewed proxy and a certificate-validating client.

## Render in scratch

Run as an ordinary user. Supply reviewed values for every variable.

```bash
bash tools/tower/ci/routed-tap.sh "$NEW_DIR" "$TRIAL_TAG" "$GUEST_IP" "$PROXY_PEER_IP" \
  "$PROXY_PORT" "$PROXY_PEER_IF" "$PROXY_UPLINK_IF" "$HOST_PINS" "$SITE_CIDRS" \
  "$HOST_UPLINK_IF" "$TRANSIT_PROXY_IP" "$RETURN_MODE"
```

Use `routed` when the upstream has a verified return route to the dedicated proxy /32. Use `masquerade` only when the selected uplink needs source NAT. That rule matches the trial input interface, source /32, four destination pins, outgoing interface and TCP port 443. The renderer delegates pin and site validation to the existing probe renderer. Review fresh A records on a trusted system, including aliases and expiry, the site WAN/hairpin /32 and publicly numbered local networks. Re-render on a pin or uplink change.

## Owner inventory before any live staging

Keep these results local. Use read-only inspection from an owner console. Record the uplink ifindex, IP, gateway, namespace, selected source, routing tables and interface masters. Include both IPv4 and IPv6. Confirm no trial resource or address already exists.

```bash
sudo nft -a list ruleset
sudo ip tuntap show
sudo ip -details link show
sudo bridge link show
sudo ip address show
sudo ip -4 rule show
sudo ip -6 rule show
sudo ip -4 route show table all
sudo ip -6 route show table all
sudo ip neigh show
sudo ss -lntup
sudo sysctl net.ipv4.ip_forward net.ipv6.conf.all.forwarding
sudo virsh -c qemu:///system net-list --all
sudo virsh -c qemu:///system list --all
sudo conntrack -L -f ipv4 --orig-src "$TRANSIT_PROXY_IP"
sudo tc qdisc show
sudo tc filter show dev "$HOST_UPLINK_IF" ingress
sudo tc filter show dev "$HOST_UPLINK_IF" egress
```

Inspect network XML and interface lists for relevant domains and networks. Check XDP, tc/BPF redirects, hardware and software flow offload, legacy iptables/ip6tables including NAT, and firewall reload managers. Use `bpftool net show`, `iptables-legacy-save` and `ip6tables-legacy-save` where applicable. Check policy routes, DNAT/SNAT and other base chains against each pin with the intended transit source and ingress device. Unaccounted alternate paths, overlapping routes, global flushes, forced NAT, automatic link management or an unavailable inspection leave staging blocked. Existing forwarding is an input to the review. Do not toggle it.

For a read-only route check, inspect `ip -4 route get "$PIN"` for each reviewed address. Once a trial tap exists *down and unattached*, also inspect `ip -4 route get "$PIN" from "$TRANSIT_PROXY_IP" iif "$TRIAL_TAP"` and the reverse route. A failed or ambiguous lookup is a stop. Preserve before/after snapshots privately, including nft table handles, the existing network definitions and daemon ownership. Check actual upstream return routing for routed mode.

The generated host policy is a single nft transaction. Reserve the fresh tag and static MAC pair. Create only the dedicated tap, down, unbridged, unaddressed, with no guest or other process attached. Record its ifindex. Verify the expected link identity, no alternate attachments, no offload or redirect, and absence of both trial tables. Apply the external guards before setting the tap up or attaching the paused proxy. Use only a host /32, proxy /32, static peer routes and permanent neighbor entries with the rendered MACs. On the proxy, route only the approved destinations via the transit host. On the host, the route back to the proxy must select this tap. Check each pin's actual next hop and confirm traffic addressed to the host and trial-local/LAN ranges cannot be forwarded. Keep the guest-to-proxy policy and the proxy-local default deny in place. No DHCP, DNS, IPv6, host Squid, bridged uplink, or general NAT is needed.

The forward policy checks source, destination, ingress and egress and admits only new TCP SYNs and established traffic. The reverse rule requires a tracked reply to the original source, pin and port. The tap ingress and egress hooks drop other frame types and reject IPv4 options and fragments. Host input and output involving the tap are denied; unrelated traffic continues through the existing policy. Validate local MTU and MSS if TLS stalls. Review the exact tables, counters, guest interfaces and negative canaries before allowing the four fixed TLS checks. Only inside that reviewed guest, the generated `probe-fixed.sh --probe` checks CONNECT status, TLS verification and the HTTP status at each root URL. It neither follows redirects nor records response bodies or headers.

## Retirement

Pause and disconnect the exact disposable proxy first. With both guards still installed, take down the dedicated tap and verify no peer remains. Match its recorded ifindex, MAC, owner and trial route before deleting that tap. Check that its routes/neighbors disappear and no trial policy route or live NAT/conntrack flow survives that could be reused. Let scoped state expire before reusing addresses. Match the recorded nft tables/handles to this trial before using `retire-host-tables.nft` to delete the two trial tables atomically. Retire the separate guest link using its original manifest. Compare inventory with the pre-trial export, including previously active rules, bridges, forwarding, SSH listener and uplink route. The renderer omits a live apply wrapper because the inventory, resource ownership and independently verified scope are site-specific.

## Disposable packet tests

```bash
bash tools/tower/ci/test-proxy-egress.sh --routed
bash tools/tower/ci/test-proxy-egress.sh --masquerade
```

Both use a fresh namespace with only loopback before creating veth endpoints, a router, isolated guest link and synthetic Squid/origin. The test first exercises the external filter with the proxy's own firewall absent. The lifecycle check installs the policy on a down kernel TAP and deletes it before the packet tests. A veth peer then models the Ethernet frames of the tap. The synthetic HTTP origin intentionally serves cleartext inside CONNECT to test byte delivery and the TLS failure path. A separate curl double checks the argument list, cleared environment and four sanitized receipts. This does not validate an actual Tower tap, live guest certificates, external routes, or a GitHub job.
