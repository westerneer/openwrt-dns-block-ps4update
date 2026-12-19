# PS4 system-update endpoint notes

This document records the evidence used to choose the runtime dnsmasq rule:

```text
/ps4.update.playstation.net/
```

The tool does not install the individual host list below. dnsmasq's domain form matches the named domain and its subdomains on complete DNS-label boundaries, so one narrow suffix covers current and previously observed regional names without blocking the wider PlayStation Network or shared CDNs.

## Observed exact hosts

The following exact `d`, `f`, and `h` regional names recur in PS4 Developer Wiki captures and public PS4 update blocklists:

```text
dau01.ps4.update.playstation.net
dbr01.ps4.update.playstation.net
dcn01.ps4.update.playstation.net
deu01.ps4.update.playstation.net
dhk01.ps4.update.playstation.net
djp01.ps4.update.playstation.net
dkr01.ps4.update.playstation.net
dmx01.ps4.update.playstation.net
dru01.ps4.update.playstation.net
dsa01.ps4.update.playstation.net
dtw01.ps4.update.playstation.net
duk01.ps4.update.playstation.net
dus01.ps4.update.playstation.net

fau01.ps4.update.playstation.net
fbr01.ps4.update.playstation.net
fcn01.ps4.update.playstation.net
feu01.ps4.update.playstation.net
fhk01.ps4.update.playstation.net
fjp01.ps4.update.playstation.net
fkr01.ps4.update.playstation.net
fmx01.ps4.update.playstation.net
fru01.ps4.update.playstation.net
fsa01.ps4.update.playstation.net
ftw01.ps4.update.playstation.net
fuk01.ps4.update.playstation.net
fus01.ps4.update.playstation.net

hau01.ps4.update.playstation.net
hbr01.ps4.update.playstation.net
hcn01.ps4.update.playstation.net
heu01.ps4.update.playstation.net
hhk01.ps4.update.playstation.net
hjp01.ps4.update.playstation.net
hkr01.ps4.update.playstation.net
hmx01.ps4.update.playstation.net
hru01.ps4.update.playstation.net
hsa01.ps4.update.playstation.net
htw01.ps4.update.playstation.net
huk01.ps4.update.playstation.net
hus01.ps4.update.playstation.net
```

Also observed in Sony-hosted PS4 update/reinstallation download URLs:

```text
pc.ps4.update.playstation.net
```

`pc` is important because it does not follow the older `<letter><region>01` pattern. The chosen suffix covers it without needing to predict a prefix convention.

### Interpreting the families

Captured PS4 traffic on the PS4 Developer Wiki shows, for example:

- `fus01.ps4.update.playstation.net` and `feu01.ps4.update.playstation.net` serving regional `ps4-updatelist.xml` requests;
- `deu01.ps4.update.playstation.net` serving `PS4UPDATE.PUP` image URLs;
- the update package URL structure under `/update/ps4/image/...`.

Community lists expand the same regional set across `d`, `f`, and `h` prefixes. Those expansions are useful observations, but they are not an official Sony contract. A hostname appearing in a public blocklist does not by itself prove its current purpose.

## Why one suffix rule is used

dnsmasq documents:

```text
--address=/<domain>/[<ipaddr>]
```

A domain with no address returns a no-such-domain response for that domain and its subdomains. Matching is by DNS labels: `ps4.update.playstation.net` covers `fus01.ps4.update.playstation.net`, but not an unrelated name that merely ends with the same characters.

OpenWrt exposes this as a dnsmasq `list address` value. The exact runtime value is therefore:

```uci
list address '/ps4.update.playstation.net/'
```

This avoids a brittle enumerated list while remaining narrower than `update.playstation.net` or `playstation.net`.

## Deliberately excluded domains

Public PS4 blocking lists often include many additional names. This project intentionally does **not** add them at runtime.

| Example excluded name/pattern | Reason for exclusion |
|---|---|
| `dl.playstation.net`, `*.np.dl.playstation.net`, `gs2.ww.prod.dl.playstation.net` | Broad download infrastructure may serve games, applications, metadata, certificates, or other consoles. |
| `playstation.sony.akadns.net`, `*.akamai.net`, `*.edgesuite.net` | Shared DNS/CDN infrastructure; blocking it can affect unrelated Sony and non-Sony traffic. |
| `store.playstation.com`, account/auth/session hosts | Breaks store, login, account, or PSN functionality rather than narrowly targeting system-update lookup. |
| `*.community.playstation.net`, telemetry, event, STUN, friends, party hosts | Community, networking, telemetry, and social services are not a narrow system-update boundary. |
| `update.playstation.net` | Parent namespace is broader than the PS4-specific subtree and may include other products or workflows. |
| Direct CDN IP addresses | Shared, changeable, difficult to attribute, and unsafe to block globally. |

Some excluded hosts may participate in an update transaction. They remain excluded because the collateral-damage risk is higher and their purpose is not sufficiently narrow. The project makes no guarantee that Sony will never introduce an update path outside `ps4.update.playstation.net`.

## Provenance and evidence quality

Sources reviewed on 2026-12-19:

1. **Sony PlayStation Support — automatic downloads and updates**  
   <https://www.playstation.com/en-us/support/hardware/automatic-updates-playstation/>  
   Primary source for PS4 settings and automatic system-software behavior. Sony's support material does not publish a stable, exhaustive DNS allow/block contract.

2. **Sony PlayStation Support — PS4 system software**  
   <https://www.playstation.com/en-us/support/hardware/ps4/system-software/>  
   Primary source for official update and reinstallation workflows. Sony-hosted download links have exposed `pc.ps4.update.playstation.net`.

3. **dnsmasq manual**  
   <https://thekelleys.org.uk/dnsmasq/docs/dnsmasq-man.html>  
   Primary source for `--address=/<domain>/[<ipaddr>]`, suffix/subdomain matching, and the no-address NXDOMAIN behavior.

4. **PS4 Developer Wiki — Online Connections**  
   <https://www.psdevwiki.com/ps4/Online_Connections>  
   Community technical capture showing PS4 user agents and update-list/package traffic using exact `f*` and `d*` hosts.

5. **PS4 Developer Wiki — Ps4-updatelist.xml**  
   <https://www.psdevwiki.com/ps4/Ps4-updatelist.xml>  
   Community documentation of update-list XML and package URL structure. This is reverse-engineered evidence, not official Sony documentation.

6. **djdarien/ps4updateblock public list**  
   <https://github.com/djdarien/ps4updateblock/blob/main/ps4-PSNupdateblock.txt>  
   Community list containing the repeated `d`, `f`, and `h` regional families, plus many broad entries that this project excludes.

7. **paradoxx1-real/ps4-dns-block-list public list**  
   <https://github.com/paradoxx1-real/ps4-dns-block-list/blob/main/dnsm.txt>  
   Independent community comparison source. It likewise mixes narrow update names with broad PSN/CDN names.

8. **phoanglong/ps4-dns-block public list**  
   <https://github.com/phoanglong/ps4-dns-block/blob/main/ps4-block>  
   Another public compilation used only to cross-check repeated exact host observations.

### Method

- Start with observed PS4 update-list and package URLs, not a generic “block PSN” list.
- Identify their common product-specific DNS suffix.
- Verify dnsmasq's suffix behavior in the upstream manual.
- Cross-check exact region names across multiple public lists.
- Include the distinct `pc.ps4.update.playstation.net` observation.
- Reject broad/shared names even when public lists label them “update” related.
- Treat every endpoint conclusion as time-sensitive and avoid any “bulletproof” claim.
