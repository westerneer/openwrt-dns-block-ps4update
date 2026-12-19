# Block PS4 system-update DNS on OpenWrt

`ps4_update_block.sh` is a self-contained BusyBox `ash`-compatible `/bin/sh` tool for OpenWrt. It manages one deliberately narrow dnsmasq rule:

```text
/ps4.update.playstation.net/
```

dnsmasq treats that domain expression as a label-aware suffix, so it covers regional names such as `fus01.ps4.update.playstation.net`, download names such as `deu01.ps4.update.playstation.net`, and `pc.ps4.update.playstation.net`. It does **not** add broad PlayStation Network, account, store, game-download, telemetry, Akamai, or shared CDN domains.

This is a risk-reduction tool, not a “bulletproof” guarantee. Read [Limitations](#limitations).

## Requirements

- OpenWrt with UCI, dnsmasq, and the standard init scripts
- a UCI CLI supporting `-P <savedir>` private staging (the script detects and refuses older implementations)
- root access
- `/bin/sh` compatible with BusyBox ash
- firewall hardening additionally requires the OpenWrt firewall service and `awk`

The tool validates the selected UCI section, refuses pre-existing pending UCI changes, serializes itself with a `mkdir` lock, stages its work in a private UCI `-P` directory, checks each mutation/commit/restart, and attempts a best-effort semantic rollback after a service-restart failure.

## Install

Copy the script to the router, for example:

```sh
scp ps4_update_block.sh root@192.168.1.1:/root/
ssh root@192.168.1.1
chmod 0700 /root/ps4_update_block.sh
```

Optionally install it on the command path:

```sh
install -m 0755 /root/ps4_update_block.sh /usr/sbin/ps4-update-block
```

The examples below use `/root/ps4_update_block.sh`. Substitute `ps4-update-block` if installed in `/usr/sbin`.

## Usage

```sh
/root/ps4_update_block.sh on
/root/ps4_update_block.sh off
/root/ps4_update_block.sh status
/root/ps4_update_block.sh harden-on <MAC-or-IPv4/CIDR>
/root/ps4_update_block.sh harden-off
/root/ps4_update_block.sh harden-status
/root/ps4_update_block.sh help
```

Examples:

```sh
# Manage the DNS rule
/root/ps4_update_block.sh on
/root/ps4_update_block.sh status
/root/ps4_update_block.sh off

# Optional classic-DNS interception for one PS4
/root/ps4_update_block.sh harden-on aa:bb:cc:dd:ee:ff
/root/ps4_update_block.sh harden-on 192.168.1.44/32
/root/ps4_update_block.sh harden-status
/root/ps4_update_block.sh harden-off
```

The default dnsmasq target is `@dnsmasq[0]`. A router with multiple dnsmasq instances can select a safe anonymous index or simple named section:

```sh
PS4_DNSMASQ_TARGET='@dnsmasq[1]' /root/ps4_update_block.sh on
PS4_DNSMASQ_TARGET='guest_dns' /root/ps4_update_block.sh status
```

The script resolves an anonymous selector to its current generated `cfg…` ID and stores that snapshot in its marker. Generated IDs can change when anonymous sections are reordered. If that happens, the normal selector reports drift and refuses destructive action rather than transferring ownership to another dnsmasq instance. Do not assume the old stored ID can still be used; rediscover and inspect the intended section manually. Values containing shell syntax, whitespace, or arbitrary UCI paths are rejected; the script never uses `eval`.

## Behavior and ownership

`on` adds only this dnsmasq list value:

```uci
list address '/ps4.update.playstation.net/'
```

It also creates a named marker in the `dhcp` package:

```uci
config ps4_update_block 'ps4_update_block'
        option schema '1'
        option target 'cfg01411c'  # example identity snapshot resolved from @dnsmasq[0]
        option rule '/ps4.update.playstation.net/'
        option owns_address '1'
```

If the exact DNS rule already exists before first use, the marker records `owns_address '0'`. `off` then removes only the marker and preserves the external rule. Missing, corrupt, incompatible, or drifted markers fail safe: the tool refuses a destructive change instead of guessing who owns the rule.

The tool restarts dnsmasq after a committed DNS change for compatibility across OpenWrt releases. Repeated `on`/`off` operations that require no change do not restart it.

Before an operation, the normal UCI package must have no pending changes. The tool validates its desired state in a private `uci -P` directory. Because real UCI deliberately makes `-P commit` a no-op, the validated deltas are translated into one ordinary `uci batch` containing the real commit. Since real `uci batch` can hide individual command failures, the tool first requires ordinary `uci changes <package>` to be empty after the batch (proving the final commit consumed the deltas), then reads the committed state back through UCI. It refuses success unless both checks pass; a guarded semantic rollback is attempted on a committed-state mismatch, while leftover uncommitted deltas are reported as a partial state and the service is not restarted. The normal delta area is checked again immediately before that batch. This greatly narrows—but cannot eliminate—the race with another administrator or LuCI process; avoid changing the same package while this tool runs. The tool never package-reverts somebody else's ordinary pending deltas.

## Optional DNS hardening

`harden-on` creates one deterministic named firewall redirect:

```uci
config redirect 'ps4_update_dns_hardening'
        option name 'PS4 force classic DNS'
        option src 'lan'
        option src_dport '53'
        option proto 'tcp udp'
        option target 'DNAT'
        option dest_port '53'
        option family 'ipv4'
        option src_mac 'aa:bb:cc:dd:ee:ff'  # or option src_ip ...
```

It redirects classic IPv4 TCP/UDP DNS on port 53 from the selected device to the router, assuming the device is in the `lan` firewall zone and the traffic traverses the router. A conflicting or modified section with that name is never overwritten or deleted. The firewall service is restarted after a change, with rollback on restart failure where possible.

Prefer a MAC address. If using an IPv4 address/CIDR, give the PS4 a static DHCP lease so its address does not change. LuCI normally exposes this under **Network → DHCP and DNS → Static Leases**. IPv6 selectors are intentionally rejected: firewall3 cannot implement an IPv6 redirect, and silently claiming equivalent firewall4 coverage would be unsafe. Classic DNS over IPv6 therefore remains a documented bypass unless you add and verify a separate router policy.

## PS4 settings

On the PS4, also disable automatic system-software downloads:

1. Open **Settings → System → Automatic Downloads**.
2. Clear **System Software Update Files**.
3. Review **Settings → Power Save Settings → Set Features Available in Rest Mode → Stay Connected to the Internet** if you do not need network access in Rest Mode.
4. Leave DNS set to **Automatic** so the console receives the router's DNS server through DHCP.

Menu wording can vary by system-software version and region. These console settings complement the router rule; neither is a guarantee.

## Status and exit codes

`status` is read-only with respect to UCI and reports:

| Code | State | Meaning |
|---:|---|---|
| `0` | `enabled-owned` | Marker is valid, owns the rule, and exactly one rule is present. |
| `1` | `disabled` | No marker and no matching rule. |
| `2` | `enabled-external` | The identical rule is external/preserved. |
| `3` | `drift` | Marker and rule/target no longer agree. |
| `4` | `error` | Validation, pending changes, corrupt marker, or incompatible marker collision. |

`harden-status` uses `0` for enabled, `1` for disabled, `3` for collision/drift, and `4` for validation or UCI errors.

Mutation commands normally return `0` on success, `1` on a refused/failed operation that was unchanged or rolled back, `2` when a partial state may remain, and `64` for invalid CLI usage.

## Limitations

- The DNS rule works only when the PS4's query reaches this dnsmasq instance.
- Hardening only intercepts classic DNS on TCP/UDP port 53. It does **not** stop DNS-over-HTTPS (DoH), DNS-over-TLS (DoT), DNS-over-QUIC, direct IP connections, VPNs, proxies, or other tunnels.
- IPv6 clients can bypass expectations through another DNS server, a different routed path, or firewall behavior that does not match the local topology. Test both A and AAAA resolution from the PS4 network.
- Sony can change hostnames or update behavior. The exact suffix is intentionally narrow to avoid breaking shared PSN and CDN services.
- Blocking system-update lookup may affect update checks and may change console error behavior. It is not a substitute for backups or careful console operation.
- The script does not claim that game updates, PSN sign-in, or every firmware-delivery path will remain unaffected forever; it merely avoids knowingly blocking broad shared endpoints.

## Recovery

First inspect state; do not delete an identical DNS rule if ownership is uncertain:

```sh
uci changes dhcp
uci show dhcp.ps4_update_block
uci show 'dhcp.@dnsmasq[0]'  # discovery only; marker stores the resolved cfg ID
uci changes firewall
uci show firewall.ps4_update_dns_hardening
```

A stale lock can be removed only after confirming no instance is running:

```sh
rm -rf /var/lock/ps4-update-block.lock
```

If the marker is valid and says `owns_address='1'`, but normal `off` cannot run, a manual recovery is:

```sh
# Locate the currently intended dnsmasq section and confirm it owns the rule.
uci show dhcp | grep "address='/ps4.update.playstation.net/'"
# Substitute the verified current section selector below:
uci del_list 'dhcp.@dnsmasq[CURRENT_INDEX].address=/ps4.update.playstation.net/'
uci delete dhcp.ps4_update_block
uci commit dhcp
/etc/init.d/dnsmasq restart
```

If `owns_address='0'`, remove only the marker and preserve the address rule. If the marker is missing/corrupt, make a backup and determine ownership manually; the script intentionally refuses to guess.

To remove a recognized hardening section manually:

```sh
uci show firewall.ps4_update_dns_hardening
uci delete firewall.ps4_update_dns_hardening
uci commit firewall
/etc/init.d/firewall restart
```

If a command reports a **partial-state error**, inspect both committed UCI and service status before retrying:

```sh
uci show dhcp
/etc/init.d/dnsmasq status
uci show firewall
/etc/init.d/firewall status
```

## Endpoint and source methodology

See [docs/ps4-update-endpoints.md](docs/ps4-update-endpoints.md). The runtime rule was selected by combining:

- Sony support documentation for PS4 update behavior and settings;
- dnsmasq's documented label-aware suffix semantics;
- observed PS4 update-list/download URLs documented by the PS4 Developer Wiki;
- comparison with public community blocklists.

Community lists were used as leads, not as authority. Broad/shared entries in those lists were deliberately excluded.

## Tests

The tests use isolated mocked UCI and init scripts; they do not touch the host's OpenWrt configuration.

```sh
sh -n ps4_update_block.sh
sh -n tests/test.sh
./tests/test.sh
```
