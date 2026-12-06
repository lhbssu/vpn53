# Changelog

All notable changes to this project are documented here.
Format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [1.3.0] - 2026-12-06

### Removed

- **`reality-relay.sh` is gone.** The relay is out of scope: this project is one
  thing, an OpenVPN over UDP/53 deployer. Anyone who needs a DNAT hop can add
  the two iptables lines directly, and `docs/troubleshooting.md` §5.2 still
  explains the WAN-scoped rule that avoids hijacking tunnel-side HTTPS.
- Deployer no longer prints a "TCP relay is a separate tool" hint.
- `scripts/lint.sh` now lints a single script.

### Changed

- README is single-purpose again: no relay section, no install line for it.
- The `ERR_CERT_COMMON_NAME_INVALID` FAQ entry now describes the raw iptables
  fix instead of pointing at the removed script.

## [1.2.0] - 2026-12-06

### Added

- **Multi-distro support**: Debian/Ubuntu (apt), RHEL/Rocky/Alma/Fedora
  (dnf/yum), plus best-effort pacman/apk. Package list and the OpenVPN unit
  name (`openvpn-server@` vs `openvpn@`) are detected at runtime.
- **Multi-cloud public IP detection**: Aliyun, Tencent Cloud, AWS, GCP
  (with Metadata-Flavor header), DigitalOcean, Azure, then `api.ipify.org`,
  `ifconfig.me`, `ip.sb` as fallbacks. `valid_ipv4` rejects junk responses.
- `--check` preflight mode: reports system, package manager, interface, public
  IP, port availability and tunnel parameters without touching anything.
- **Automatic port fallback**: if UDP/53 is held by something that is not
  systemd-resolved, the script tries 5353, 5533, 1053, 4433, 8443 and continues
  instead of aborting. `--no-port-fallback` restores the old fail-fast behavior.
- Command fallbacks: `ss` -> `netstat`, `curl` -> `wget`.

### Changed

- firewalld-era persistence detected: `netfilter-persistent` on Debian,
  `iptables-services` (`/etc/sysconfig/iptables`) on RHEL.
- Re-running against an existing deployment now detects its own `openvpn`
  listener on the port instead of mistaking it for a conflict and falling back
  to another port.
- `easy-rsa` located via probe (`/usr/share/easy-rsa`, `.../3`, `.../3.1`).
- Pushed DNS changed to `1.1.1.1` + `223.5.5.5` so non-China hosts resolve too.

### Removed

- `-y/--yes`: the script is non-interactive by default, the flag was noise.

## [1.1.0] - 2026-12-06

### Changed

- **Split TCP/UDP relay out of the deployer.** `vpn53.sh` now does one thing:
  bring up the UDP/53 tunnel. Relay is `reality-relay.sh`, a separate tool with
  its own lifecycle (`--list`, `--remove`, repeatable `-t`, `-P tcp|udp|both`).
  Removed `--reality` / `--reality-port` from the deployer; a stale
  `REALITY_TARGET=` env var is now simply ignored instead of silently adding a
  DNAT rule that hijacks tunnel-side HTTPS.
- README restructured: relay lives in its own section instead of being a
  deployer flag.

## [1.0.0] - 2026-12-06

### Added

- One-shot deployer for OpenVPN over UDP/53 on Debian/Ubuntu
- `reality-relay.sh`: standalone TCP/UDP DNAT relay hop, scoped to the WAN
  interface so tunnel-side HTTPS is never hijacked
- easy-rsa PKI bootstrap (CA, server, client, DH) with reuse of existing PKI
- Inline client `.ovpn` generation (CA + client cert + key embedded)
- Kernel tuning: BBR, fq, 16 MB socket buffers, `netdev_max_backlog`
- Tunnel MTU 1400 + MSS clamp to avoid fragmentation inside UDP encapsulation
- iptables NAT with idempotent rule checks (`iptables -C`)
- Persistent `fq` qdisc via systemd unit
- ~~Optional TCP DNAT passthrough (`--reality HOST:PORT`)~~ — moved to
  `reality-relay.sh` in 1.1.0
- `--uninstall` for clean removal of service, config and firewall rules
- DCO detection in the post-deploy summary

### Fixed

- Certificates are installed into `/etc/openvpn/server/` because
  `openvpn-server@.service` runs with `ProtectHome=yes` and cannot read `/root`
- `systemd-resolved` DNS stub is disabled automatically so port 53 is free,
  with `/etc/resolv.conf` repointed and a fallback resolver written if needed
- Background auto-update timers are disabled to avoid dpkg lock contention and
  bandwidth stealing during operation
- Client profile omits `persist-key` (ignored since 2.6) and never emits
  `no-replay` (removed in 2.6), keeping profiles valid across 2.5 / 2.6 / 2.7

### Notes

- SoftEther's "OpenVPN Clone" is intentionally not supported: its data channel
  packet-id handling does not follow the OpenVPN spec, producing
  `bad packet ID (may be a replay)` on 2.6+ clients and unidirectional data
  loss even with `no-replay`. A standards-compliant server is used instead.
