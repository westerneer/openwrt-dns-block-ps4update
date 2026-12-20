# PS4 system and game-update endpoint notes

This document records why the runtime rule is now:

```text
/playstation.net/
```

This is an intentionally aggressive policy. It blocks the `playstation.net` apex and every descendant, including many services unrelated to updates.

## Observed PS4 system-software endpoints

PS4 system update lists, packages, and feature pages use the dedicated subtree:

```text
*.ps4.update.playstation.net
```

Observed families include:

- `f<region>01.ps4.update.playstation.net` — update-list XML;
- `d<region>01.ps4.update.playstation.net` — system/recovery PUP packages;
- `h<region>01.ps4.update.playstation.net` — update feature pages;
- `pc.ps4.update.playstation.net` — Sony's official PC-download path.

Examples:

```text
fus01.ps4.update.playstation.net
feu01.ps4.update.playstation.net
dus01.ps4.update.playstation.net
deu01.ps4.update.playstation.net
hus01.ps4.update.playstation.net
pc.ps4.update.playstation.net
```

## Observed PS4 game and application endpoints

The PS4 Developer Wiki documents the standard game-patch flow under `dl.playstation.net`.

### Patch-version metadata

```text
gs-sec.ww.np.dl.playstation.net
```

Observed URL form:

```text
http://gs-sec.ww.np.dl.playstation.net/plo/np/<TITLE_ID>/<hash>/<TITLE_ID>-ver.xml
```

The XML describes available application versions and links to patch content.

### Patch manifests and packages

```text
gs2.ww.prod.dl.playstation.net
```

Observed patch paths use `ppkgo`:

```text
http://gs2.ww.prod.dl.playstation.net/gs2/ppkgo/prod/<TITLE>/<revision>/<hash>/...
```

This host serves patch JSON, PlayGo manifests, change information, cumulative/delta packages, and package chunks.

The same host also serves base games and additional content through paths such as `appkgo` and `acpkgo`. DNS cannot distinguish those URL paths, so blocking the host also blocks Store game downloads and DLC.

### Other download infrastructure

Observed/community-listed names under the same suffix include:

```text
tmdb.np.dl.playstation.net
ps4-eb.ww.np.dl.playstation.net
ps4-system.sec.np.dl.playstation.net
psn-rsc.prod.dl.playstation.net
apollo.dl.playstation.net
apollo2.dl.playstation.net
themis.dl.playstation.net
crepo.ww.dl.playstation.net
fswitch.dl.playstation.net
rnps-crl.dl.playstation.net
```

These are not all exclusively patch servers. They can provide title metadata, resources, certificates, entitlements, applications, or other PSN content.

## Why `/playstation.net/` was selected

A narrower maximum-evidence update rule would be:

```text
/ps4.update.playstation.net/
/dl.playstation.net/
```

The project instead uses `/playstation.net/` because the requested policy is to replace firmware-only behavior with maximum-coverage system and game-update blocking, accepting PSN collateral damage.

The broad suffix:

- covers the verified firmware subtree;
- covers verified game patch metadata and package hosts;
- covers additional Sony download and update-related services copied across public lists;
- avoids depending on a brittle enumeration of individual hosts;
- also blocks account, community, telemetry, networking, and other PSN services under the same parent domain.

This is a deliberate availability tradeoff, not evidence that every `playstation.net` host delivers updates.

## What the rule does not cover

Even this broad rule cannot guarantee that every game-related download is blocked:

- Sony can introduce domains outside `playstation.net`;
- a game can download content from its publisher's own servers;
- custom launchers and MMOs can have independent patch systems;
- direct IP, cached DNS, DoH/DoT/DoQ, VPN, proxy, and IPv6 resolver paths can bypass classic DNS filtering;
- content already downloaded to the console is unaffected.

Blocking all publisher-operated traffic would require a device-scoped WAN-deny policy or a maintained per-game allow/deny firewall, not a finite Sony DNS list.

## dnsmasq behavior

The dnsmasq manual documents the no-address form:

```text
--address=/<domain>/
```

It returns a no-such-domain response for the domain and its subdomains on DNS-label boundaries. OpenWrt represents the selected rule as:

```uci
list address '/playstation.net/'
```

This covers `gs2.ww.prod.dl.playstation.net` but does not match an unrelated domain that merely contains the same characters.

## Sources reviewed

Reviewed on 2026-12-20:

1. Sony PlayStation Support — PS4 system software
   <https://www.playstation.com/en-us/support/hardware/ps4/system-software/>

2. dnsmasq manual — `--address` domain semantics
   <https://thekelleys.org.uk/dnsmasq/docs/dnsmasq-man.html>

3. PS4 Developer Wiki — Online Connections, including game update XML and `ppkgo` package examples
   <https://www.psdevwiki.com/ps4/Online_Connections>

4. PS4 Developer Wiki — PS4 update-list structure
   <https://www.psdevwiki.com/ps4/Ps4-updatelist.xml>

5. `ahyaghoubi/psxdownloadhelper` CDN patterns
   <https://github.com/ahyaghoubi/psxdownloadhelper/blob/main/docs/cdn-patterns.md>

6. `djdarien/ps4updateblock` public comparison list
   <https://github.com/djdarien/ps4updateblock/blob/main/ps4-PSNupdateblock.txt>

7. `phoanglong/ps4-dns-block` public comparison list
   <https://github.com/phoanglong/ps4-dns-block/blob/main/ps4-block>

Community lists were treated as leads rather than proof. Their broad titles often mix firmware, game content, telemetry, social, certificate, Store, and generic CDN endpoints.
