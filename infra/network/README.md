# Production network migration

This topology targets the `home-server` Compose project on `home-server-alt`
(`/srv/Home-Server`). Production data and named volumes are preserved during
network recreation. Do not use `docker compose down -v`.

## Outbound access

- Cloudflared, Grafana, the Pterodactyl panel and Wings have dedicated routed
  /30 bridges. Grafana needs its Tailscale data sources and webhook delivery.
- Vault, PostgreSQL, MariaDB, database exporters, CloudBeaver, registry,
  Redis, and the monitoring collectors use internal bridges. Prometheus has a
  separate internal /30 to scrape the host node exporter.
- Nginx publishes its normal HTTP and HTTPS ports on a single-container /30.
  The host firewall prohibits new forwarded traffic from that bridge while
  allowing established replies and the local Pi-hole web UI connection.
- The Wings SaaS network retains internet access but blocks direct tenant
  communication, host services and private destinations through the shared
  bridge. The dedicated links below provide authorized infrastructure access.

Production listeners bind Pi-hole web UI to 172.16.240.1:8080 and node exporter
to 172.16.240.205:9100. The nftables policy further restricts their access to
the designated bridge and peer IP. DNS remains available through Pi-hole's
LAN-facing host sockets.

## External Compose projects

Append the matching file from `overlays/` after each existing production
Compose configuration. The files preserve the existing service definitions
and change their network attachment. Copy the changes into the respective
project repositories or continue using the same overlay on future deployments.

| Project directory | Overlay |
| --- | --- |
| /srv/ITskolar-System | itskolar.yaml |
| /srv/ModMailBot | modmail.yaml |
| /srv/Pearl-Horizon-Airlines | pearl.yaml |
| /srv/CS-Bot | cs-bot.yaml |

If ITskolar later enables its own Modmail service, additionally apply
`itskolar-modmail.yaml` to give it an independent database link. The standalone
ModMailBot gets a /30 internet bridge for Discord access. The existing CS-Bot
default network remains its outbound network.

The latest Cloudflare tunnel configuration routes ITskolar directly to
`itskolarsystem:443`. The new tunnel link preserves this alias. The
`auth.itskolarngbayan.xyz` route currently refers to the missing
`itskolarngbayan:443` origin. Determine which service owns authentication
before changing that separate Cloudflare route.

## SaaS workload infrastructure links

The Wings-managed bridge is still `pterodactyl_nw` (interface
`pterodactyl0`, gateway 172.30.0.1), but its IPv4 prefix is /28. The gateway
and existing allocation IPs stay the same. Its IPv6 ULA prefix is retained.
Wings does not resize an existing network, so the existing bridge must be
recreated during the migration.

For each authorized bot, define a separate internal isolated /31 network in
the infrastructure Compose file and attach the relevant infrastructure
service. Add the exact Wings server UUID, full Docker network name, and
required DNS alias to `wings-links.tsv`. Use one line per connection; a bot
can have multiple independent links (for example one to Nginx and one to
PostgreSQL). Never attach the database or Nginx to the shared SaaS bridge.
Grant a matching scoped database account or Vault policy as appropriate.

The root-owned reconciliation timer attaches only running containers carrying
the Wings server labels and only to gatewayless /31 bridges. It restores
the attachment after a restart or recreation within approximately 10 seconds.
Staffpanelicious uses the stable DNS alias `staffpanelicious` instead of its
container UUID. No additional Docker-socket container is required.

## Cutover

Schedule a maintenance window. First back up the current Compose and Wings
configuration, and record the Wings servers that are running, stopped or
created and their allocations. Verify all allocations fit the reduced subnet
and that the host has nftables installed. Stop Wings-managed servers cleanly
via the panel. Stop Wings and the old Nginx container. Disconnect or remove
only the identified, stopped Wings runtime containers as needed until the
old network has no attached endpoints. Wings recreates those runtime
containers from the existing server records and data directories. Do not
remove workload data or volumes. Verify the panel has
retained the server and allocation records. Remove the old empty network,
then let Wings recreate it from the updated configuration.

Start the updated infrastructure Compose project so its dedicated bridges
exist. Recreate each external application's containers using its overlay
before retiring the old shared networks. Restore the previous workload
running state via Wings.

Install the host units after the new Compose configuration and host listeners
are in place:

```sh
sudo install -d -m 0755 /etc/home-server /usr/local/libexec/home-server
sudo install -m 0644 infra/network/host-policy.nft infra/network/wings-links.tsv /etc/home-server/
sudo install -m 0755 infra/network/reconcile-wings-links.sh /usr/local/libexec/home-server/
sudo install -m 0644 infra/network/home-server-network-policy.service /etc/systemd/system/
sudo install -m 0644 infra/network/home-server-wings-links.service /etc/systemd/system/
sudo install -m 0644 infra/network/home-server-wings-links.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now home-server-network-policy.service
sudo systemctl enable --now home-server-wings-links.timer
```

Review `systemctl status` and `sudo nft list table inet home_server_policy`.
The policy protects only its own table and does not flush the host's other
firewall tables. The installed units use root-owned copies under /etc and /usr/local/libexec. After changing the manifest in the repository, reinstall the corresponding root-owned copy.

Confirm all seven Prometheus targets, Pi-hole DNS/UI, the external Cloudflare
origins and Staffpanelicious API. Recreate the Staffpanelicious workload
during the maintenance window and verify its link and API are restored.
Check postgres and MariaDB connections, CS-Bot Vault access, the bot internet
connection, and that unapproved workloads cannot reach private infrastructure.
Remove obsolete shared networks only after checking that they have no
remaining endpoints. Restore the saved configuration and previous network
definitions if a critical service fails validation.
