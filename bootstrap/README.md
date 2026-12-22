# Home server bootstrap

The December 19 production maintenance reference
(`home-server-alt:~/SERVER_CONFIGURATION.md`) and December 20–21 host and
kernel audits are the sources for these files. This bootstrap targets the
Acer home server running Debian GNU/Linux 13 (trixie), amd64.

Both `setup.sh` and `new_setup.sh` use the same provisioning entry point.
Configuration under `bootstrap/etc/` mirrors the destination paths and is
installed with root ownership. Package lists, user shell configuration and
Debconf selections live alongside those files.

## Provisioning

Install Debian on the intended disk first, with a non-root administrator and
a working network connection. Run from a trusted checkout, ideally from the
physical console. The following input files are operator-supplied and should
remain outside Git:

- Administrator's SSH **public** key, if authorized_keys is not already set.
- Wi-Fi configuration for wlp1s0, if the host does not already have it.
- Optional one-time Tailscale auth-key file.
- Optional Certbot DNS Cloudflare credential file.

```sh
sudo bash setup.sh --admin bonny \
  --ssh-key /path/to/admin.pub \
  --wifi-config /path/to/wpa_supplicant.conf \
  --tailscale-key-file /path/to/tailscale-auth-key \
  --certbot-credentials /path/to/cloudflare-credentials
```

Supply only files that need provisioning. Keep private inputs mode 0600.
The script backs up replaced configuration under a private directory in
/root, installs packages, and validates the SSH and persistent firewall
configuration. It does not reboot the host or reload the live firewall,
physical network, or SSH service. The host resolver is configured during
provisioning; Tailscale enrollment takes effect immediately when requested.

This is a fresh installation/recovery bootstrap rather than an in-place
production maintenance script. Package installation can start or restart
system services. Review differences before using it on an existing
production machine.

## Production settings

| Area | Configuration |
| --- | --- |
| Boot | EFI reboot and disabled PCIe ASPM, matching the Acer workaround |
| Wi-Fi | Static 192.168.1.3/24, power saving disabled |
| Ethernet | Static 192.168.1.4/24, retained from the host |
| DNS | Independent systemd-resolved upstreams, DNSSEC, opportunistic DoT, no stub listener, mDNS or LLMNR |
| SSH | Port 5022; public keys only; no root or agent forwarding; three authentication attempts |
| Firewall | iptables-nft persistence; IPv4 and IPv6 default deny, LAN SSH range 192.168.1.2–20, Docker DNAT filtering and Tailscale |
| Kernel | Information exposure, unprivileged BPF, ptrace and ICMP redirect hardening |
| System logs | Bounded journald, native apt-listchanges logging, local Exim4, Logwatch, Wings log rotation |
| Docker | Official Debian repository, local logging driver, 10 MiB × 3 rotation |
| TLS | Certbot 5.6.0 and Cloudflare plugin in /opt/certbot; twice-daily renewal |
| Packages | Retained production administration, firmware and eMMC tools; development and former native application stacks are omitted |

The saved firewall reproduces the documented Wi-Fi LAN policy, with additional
narrow allowances for the revised Compose topology's Nginx and Prometheus
host bridges. Ethernet is configured but the documented management policy
allows SSH from the trusted range on Wi-Fi; review the firewall before relying
on Ethernet as the only recovery path. The persistent IPv6 policy is explicitly
DROP, correcting the observed gap between the saved and live IPv6 policy.
Docker and Tailscale regenerate their own runtime rules; never save the full
live ruleset as the static boot policy.

The broader legacy Docker bridge access to host web/metrics ports remains
for recovery of the current production topology. The dedicated nftables policy
in [infra/network](../infra/network/README.md) supersedes these allowances when
the redesigned topology is deployed. Install that policy and the Wings
reconciliation service as part of the coordinated network cutover, not before.

## Reboot and recovery verification

Before reboot, confirm the configuration backup and an independent console
or management path. After reboot:

```sh
cat /proc/cmdline
ip -4 address
resolvectl status
sudo sshd -T | grep -E '^(port|permitrootlogin|passwordauthentication)'
sudo iptables -S INPUT
sudo ip6tables -S INPUT
sudo iptables -L DOCKER-USER -n -v
sudo fail2ban-client status sshd
systemctl --failed
docker info --format '{{.LoggingDriver}}'
tailscale status
```

Test SSH on port 5022 from an authorized LAN address and through Tailscale.
Verify host DNS while Pi-hole is offline, then confirm Pi-hole answers both
TCP and UDP DNS when it is running.

## Certificates and application state

The documented certificate lineages are:

- `bonnybonnybon.xyz` and `*.bonnybonnybon.xyz`
- `internal.bonnybonnybon.xyz` and `*.internal.bonnybonnybon.xyz`
- `itskolarngbayan.xyz` and `*.itskolarngbayan.xyz`

Restore the protected /etc/letsencrypt tree, Certbot Cloudflare credentials,
application data, Vault unseal material, and repository secrets from trusted
recovery copies. A new credential file can be installed at
`/opt/certbot/etc/credentials` using the optional bootstrap argument. The
bootstrap installs renewal tooling and its schedule but does not issue or
revoke certificates. Confirm the existing lineages using
`sudo certbot certificates` and perform a renewal dry run during maintenance.
Certificate deployment hooks still require a tested application-specific
procedure, particularly for Vault's copied certificates.

Deploy the infrastructure with its production override:

```sh
cd /srv/Home-Server
docker compose -f compose.yaml -f compose.production.yaml config --quiet
docker compose -f compose.yaml -f compose.production.yaml up -d
```

Check the network cutover runbook before using the revised Compose topology.
Restore state and secrets first; do not prune volumes or run
`docker compose down -v` during recovery. The bootstrap does not copy private
Wi-Fi, SSH, TLS, Vault, bot or heartbeat credentials from the running host.
