# Block PS4 system and game updates on OpenWrt

`ps4_update_block.sh` is a BusyBox `ash`-compatible OpenWrt tool that installs one deliberately aggressive dnsmasq rule:

```text
/playstation.net/
```

A dnsmasq domain rule matches the named DNS suffix and all its subdomains. This covers the observed PS4 system-software hosts under `ps4.update.playstation.net` and the official PS4 game-patch metadata and package hosts under `*.dl.playstation.net`.

## Important: this blocks much more than updates

This project now favors **maximum update-blocking coverage**, as requested. While enabled, it is expected to disrupt or completely break other services using `playstation.net`, including:

- PlayStation Store downloads, games, DLC, themes, and media;
- game patch metadata and package downloads;
- PSN sign-in, account, social, telemetry, certificate, or networking services;
- other PlayStation consoles and computers using the same dnsmasq instance.

The rule is global to the selected dnsmasq instance, not limited to one PS4. Optional DNS interception can force one PS4 to use the router, but it does not make the suffix rule client-specific.

This is risk reduction, not a “bulletproof” guarantee. See [Limitations](#limitations).

## Requirements

- OpenWrt with UCI, dnsmasq, and standard init scripts
- a UCI CLI supporting `-P <savedir>` private staging
- root access
- BusyBox-compatible `/bin/sh`
- `awk` and the OpenWrt firewall service for optional DNS interception

The script detects missing `uci -P` support and refuses unsafe mutation. OpenWrt 19.07 uses an older UCI and is therefore not supported by this standalone script without a compatibility backend.

## Install

```sh
scp ps4_update_block.sh root@192.168.1.1:/root/
ssh root@192.168.1.1
chmod 0700 /root/ps4_update_block.sh
```

Optionally install it on the command path:

```sh
install -m 0755 /root/ps4_update_block.sh /usr/sbin/ps4-update-block
```

Examples below use `/root/ps4_update_block.sh`.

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

`on` blocks PS4 system updates, standard PS4 game patches, and other `playstation.net` services. `off` removes only configuration owned by this tool.

### Optional classic-DNS interception

```sh
/root/ps4_update_block.sh harden-on aa:bb:cc:dd:ee:ff
/root/ps4_update_block.sh harden-on 192.168.1.44/32
/root/ps4_update_block.sh harden-status
/root/ps4_update_block.sh harden-off
```

This creates an IPv4 firewall redirect for TCP/UDP port 53 from the selected device to the router. Prefer a MAC address. If using an IPv4 address, assign the PS4 a static DHCP lease.

IPv6 sources are intentionally rejected because firewall3 cannot provide equivalent IPv6 interception. Classic DNS over IPv6 remains a bypass unless separately disabled or filtered and verified.

## Selecting dnsmasq

The default target is `@dnsmasq[0]`. For another instance:

```sh
PS4_DNSMASQ_TARGET='@dnsmasq[1]' /root/ps4_update_block.sh on
PS4_DNSMASQ_TARGET='guest_dns' /root/ps4_update_block.sh status
```

The script records an identity snapshot for ownership checks. If anonymous UCI section identities change, it reports drift and refuses destructive action.

## Managed UCI state

`on` adds:

```uci
list address '/playstation.net/'
```

It also records ownership:

```uci
config ps4_update_block 'ps4_update_block'
        option schema '2'
        option target 'cfg01411c'
        option rule '/playstation.net/'
        option owns_address '1'
```

If the exact address rule already existed, `owns_address` is `0`, and `off` preserves the external rule.

This broader policy uses marker schema `2`. A schema `1` marker from the former firmware-only version is treated as corrupt and preserved rather than guessed. If upgrading an already-enabled installation, run `off` with the old version before replacing the script, then enable the new version. Otherwise remove the legacy `/ps4.update.playstation.net/` rule and marker manually only after confirming ownership.

The script:

- refuses pre-existing ordinary UCI changes;
- serializes its own operations with a lock;
- validates desired changes using a private UCI savedir;
- commits through a checked ordinary UCI batch;
- verifies that no uncommitted deltas remain;
- reads committed state back before restarting services;
- attempts guarded semantic rollback after incomplete commits or restart failures;
- never package-reverts another administrator's pending changes.

A narrow race with another simultaneous UCI writer cannot be eliminated. Do not edit the same DHCP or firewall package while the script runs.

## PS4 settings

Also disable automatic downloads on the console:

1. Open **Settings → System → Automatic Downloads**.
2. Clear **System Software Update Files** and application update downloads where offered.
3. Review Rest Mode network access.
4. Leave DNS on **Automatic** when using router DNS/interception.
5. Delete any update that was already downloaded before enabling the block.

## Status and exit codes

`status` reports:

| Code | State | Meaning |
|---:|---|---|
| `0` | `enabled-owned` | The tool owns the active rule. |
| `1` | `disabled` | No marker or matching rule. |
| `2` | `enabled-external` | A matching external rule is preserved. |
| `3` | `drift` | Marker, target, or rule no longer agrees. |
| `4` | `error` | Validation, pending changes, or marker collision/corruption. |

Mutation commands return `0` on success, `1` on a refused/failed operation that stayed unchanged or was rolled back, `2` when partial state may remain, and `64` for invalid usage.

## Limitations

- The PS4 must send its DNS queries through the selected dnsmasq instance.
- The broad rule affects every client using that resolver.
- It intentionally breaks many PSN and PlayStation download functions, not only updates.
- DNS interception covers only classic IPv4 DNS on TCP/UDP 53. It does not stop DoH, DoT, DoQ, VPNs, proxies, direct IP connections, or another IPv6 resolver.
- Sony may move update delivery outside `playstation.net`.
- Individual games can download data from publisher-operated domains outside Sony infrastructure. Blocking every possible in-game content updater would require a device-scoped WAN-deny policy, not a finite Sony DNS list.
- Updates already downloaded or installed, USB/Safe Mode updates, and offline media are unaffected.
- The rule may also prevent PCs from downloading official firmware files and may affect other PlayStation devices.

## Recovery

Inspect state first:

```sh
uci changes dhcp
uci show dhcp.ps4_update_block
uci show 'dhcp.@dnsmasq[0]'
uci changes firewall
uci show firewall.ps4_update_dns_hardening
```

Remove a stale lock only after confirming no process is active:

```sh
rm -rf /var/lock/ps4-update-block.lock
```

If a valid marker says `owns_address='1'` but normal `off` cannot run:

```sh
uci show dhcp | grep "address='/playstation.net/'"
# Substitute the verified current dnsmasq section:
uci del_list 'dhcp.@dnsmasq[CURRENT_INDEX].address=/playstation.net/'
uci delete dhcp.ps4_update_block
uci commit dhcp
/etc/init.d/dnsmasq restart
```

If `owns_address='0'`, remove only the marker and preserve the externally managed rule.

## Endpoint research

See [`docs/ps4-update-endpoints.md`](docs/ps4-update-endpoints.md). The selected broad suffix is based on observed PS4 system-update hosts and PS4 patch metadata/package URLs. Public blocklists were used as leads; the documentation distinguishes observed endpoints from speculative or shared infrastructure.

## Tests

```sh
sh -n ps4_update_block.sh
sh -n tests/test.sh
./tests/test.sh
```

The tests use isolated mocked UCI and init scripts and do not alter the host's OpenWrt configuration.
