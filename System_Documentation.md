# Infrastructure Documentation

> **Domain:** `bonnybonnybon.xyz`  
> **Stack:** Docker Compose · Nginx · Cloudflare Tunnel · PostgreSQL · Pi-hole · HashiCorp Vault

---

## Table of Contents

1. [Architecture Overview](#architecture-overview)
2. [Network Topology](#network-topology)
3. [Services](#services)
   - [Cloudflare Tunnel](#cloudflare-tunnel)
   - [Nginx Reverse Proxy](#nginx-reverse-proxy)
   - [PostgreSQL Database](#postgresql-database)
   - [CloudBeaver](#cloudbeaver)
   - [Flyway Migrations](#flyway-migrations)
   - [Pi-hole](#pi-hole)
   - [Docker Registry](#docker-registry)
   - [Registry UI](#registry-ui)
   - [HashiCorp Vault](#hashicorp-vault)
4. [DNS & Routing](#dns--routing)
5. [TLS / SSL](#tls--ssl)
6. [Security](#security)
7. [Observability & Logging](#observability--logging)
8. [Resource Limits](#resource-limits)
9. [Volumes & Persistence](#volumes--persistence)
10. [Environment Variables](#environment-variables)

---

## Architecture Overview

```
Internet
   │
   ▼
Cloudflare (CDN / DDoS protection)
   │  Cloudflare Tunnel (cloudflared)
   ▼
Nginx (reverse proxy, TLS termination)
   ├── registry.bonnybonnybon.xyz      → Docker Registry + UI
   ├── pgadmin.internal.bonnybonnybon.xyz → CloudBeaver
   └── pihole.internal.bonnybonnybon.xyz  → Pi-hole Web UI

PostgreSQL (shared DB, isolated network)
   └── Flyway (explicit schema migrations using Vault leases)

Pi-hole (host network, DNS resolver for the LAN)
```

All inbound traffic is routed through Cloudflare before reaching the server. The cloudflared tunnel eliminates the need to expose ports 80/443 directly to the internet for external services.

---

## Network Topology

The infrastructure Compose project allocates compact bridges within `172.16.240.0/24`. Every Nginx upstream and database client has a dedicated internal `/31` bridge using isolated gateway mode. Both endpoint addresses are available to containers. The production databases have only internal links and no default route to the internet.

| Network | Purpose | Connected Services |
|---|---|---|
| `nginx_ingress` | Published HTTP/HTTPS ports | nginx |
| `tunnel_proxy` | Cloudflare tunnel origin | cloudflared, nginx |
| `pterodactyl_services` | Panel, Wings and cache | pterodactyl, pterodactyl-wings, panel-cache |
| `registry_services` | Registry group | registry, registry-ui |
| `observability` | Isolated monitoring group | Prometheus, Grafana, Loki, Promtail, cAdvisor, nginx exporter |
| `database_observability` | Database metrics | PostgreSQL exporter, MariaDB exporter, Prometheus |

Vault has dedicated links to each database, each infrastructure Agent, Nginx and Prometheus. CS-Bot has the dedicated `vault_cs_bot` /31 link. Pi-hole runs in host network mode for LAN DNS, and Nginx reaches its UI through the host. Staging uses a dedicated `nginx_pihole` link instead. The Wings-managed Discord bot SaaS network is a /28 with inter-container communication disabled. Approved bots receive dedicated infrastructure links via the host reconciler.

The old shared proxy and database networks must be retired after external projects have moved to the dedicated links below. For the production Compose project name `home-server`, reference each network as an external network using its full name.

| External workload | External network |
|---|---|
| Modmail HTTP upstream | `home-server_nginx_modmail` |
| Pearl backend | `home-server_nginx_pearl` |
| ITskolar Nginx (direct Cloudflared origin) | `home-server_tunnel_itskolar` |
| Staffpanelicious SaaS container | `home-server_nginx_staffpanelicious` |
| ITskolar Discord bot | `home-server_postgresql_itskolar_bot` |
| ITskolar Modmail database client | `home-server_postgresql_itskolar_modmail` |
| CS-Bot Vault client | `home-server_vault_cs_bot` |

For example, declare `home-server_nginx_pearl` in the Pearl Compose project with `external: true` and attach only its backend. Preserve its DNS alias `pearl-backend` so the existing Nginx upstream resolves. Apply the equivalent attachment to each external workload, including the required upstream alias. The host reconciliation timer restores Staffpanelicious’s dedicated attachment whenever Wings recreates its container. See the [network migration and policy runbook](infra/network/README.md). A workload that needs a new database connection gets a separate `/31` bridge with that database as its other endpoint.

---

## Services

### Cloudflare Tunnel

| Property | Value |
|---|---|
| Image | `cloudflare/cloudflared:latest` |
| Container | `infra-cloudflared` |
| Networks | `cloudflared_egress`, `tunnel_proxy` |

Establishes an outbound-only encrypted tunnel from the host to Cloudflare's network. No inbound firewall ports need to be opened for external-facing services. Configured via `CLOUDFLARED_TOKEN`.

---

### Nginx Reverse Proxy

| Property | Value |
|---|---|
| Image | `nginx:alpine` |
| Container | `infra-nginx` |
| Ports | `80`, `443` |
| Networks | `nginx_ingress` and dedicated upstream links |

Acts as the central reverse proxy and TLS termination point for all services. Key configuration highlights:

- **4 worker processes**, up to 512 connections each (`epoll`)
- **Gzip compression** enabled for text, JSON, JS, CSS, SVG (level 4, min 1 KB)
- **Rate limiting** via two zones:
  - `api_limit` — 10 req/s (used for `/v2/` registry API)
  - `general_limit` — 30 req/s (used for all web UIs)
- **Real IP passthrough** — reads `CF-Connecting-IP` header so logs show the actual client IP behind Cloudflare
- **Scan blocker** (`scanblock.conf`) — blocks dotfiles (`.env`, `.git`, `.htaccess`, etc.) and sensitive filenames (`docker-compose.yml`, `*.pem`, `id_rsa`, etc.) with a 444 (silent drop) response

Virtual host configs live in `infra/nginx/conf.d/`.

---

### PostgreSQL Database

| Property | Value |
|---|---|
| Image | `postgres:18-alpine` |
| Container | `infra-database` |
| Networks | Dedicated isolated PostgreSQL client links |
| Volume | `database-data` |

Shared relational database for all services that require persistence. Each authorized client has a dedicated isolated link; PostgreSQL is not reachable directly from nginx or cloudflared.

Health check runs `pg_isready` every 10 seconds; dependent services wait for a healthy state before starting.

---

### CloudBeaver

| Property | Value |
|---|---|
| Image | `dbeaver/cloudbeaver:26.2.2` |
| Container | `infra-cloudbeaver` |
| Networks | `cloudbeaver_proxy`, `postgresql_cloudbeaver`, `mariadb_cloudbeaver` |
| URL | `https://pgadmin.internal.bonnybonnybon.xyz` |

Web-based PostgreSQL and MariaDB administration UI. Complete the administrator setup on first access. Both connection definitions use certificate and hostname verification with the database CA. Enter authorized database credentials in CloudBeaver; no database passwords are shipped in the definitions. PostgreSQL starts with the `postgres` database selected. The shared connection definitions are mounted from `infra/cloudbeaver/data-sources.json` and changes in CloudBeaver update that file. The container user must have write permission on it. Other workspace data persists in `cloudbeaver-data`.

---

### Flyway Migrations

| Property | Value |
|---|---|
| Image | `flyway/flyway:10` |
| Services | `postgresql_migration`, `mariadb_migration` |
| Networks | Dedicated migration and bootstrap links per database |
| SQL Paths | `./infra/migration/postgresql`, `./infra/migration/mariadb` |

Run explicitly before deployment with `python3 infra/vault/database/migrate.py postgresql`
and the equivalent `mariadb` command, with `COMPOSE_FILE` set to the selected base
and environment files. The helper uses dedicated AppRoles to obtain, renew and
revoke database credentials. JDBC connections verify TLS certificates and hostnames.
The official Flyway image is unchanged; the jobs are excluded from ordinary `up`
by the `migrations` profile. Fresh V1/V2 provisioning requires the separate
`*_bootstrap_migration` administrator jobs. See the
[production setup guide](infra/vault/database/DYNAMIC_MIGRATIONS.md).

---

### Pi-hole

| Property | Value |
|---|---|
| Image | `pihole/pihole:latest` |
| Container | `infra-pihole` |
| Network | `host` (host networking) |
| Timezone | `Asia/Manila` |
| URL | `https://pihole.internal.bonnybonnybon.xyz` |

LAN-level DNS resolver and ad blocker. Uses host networking to bind directly to the host's port 53 (TCP/UDP). The production web UI binds to the dedicated Nginx bridge gateway at `172.16.240.1:8080`; the host policy allows only Nginx to reach it.

Requires `NET_ADMIN`, `SYS_TIME`, and `SYS_NICE` capabilities. DNS listening mode is set to `ALL` interfaces.

---

### Docker Registry

| Property | Value |
|---|---|
| Image | `registry:2` |
| Container | `infra-registry` |
| Networks | `nginx_registry`, `registry_services` |
| Internal Port | `5000` |
| URL | `https://registry.bonnybonnybon.xyz/v2/` |

Private Docker image registry with:
- **htpasswd authentication** (`./infra/registry/auth/htpasswd`)
- **Image deletion enabled**
- Health checks on the storage driver every 10 seconds
- JSON-formatted logs

Image data is persisted in the `registry-data` volume.

The nginx vhost splits traffic:
- `/v2/` → proxied to registry API (rate limited to 10 req/s, max body 1 GB for image pushes)
- `/` → proxied to Registry UI

---

### Registry UI

| Property | Value |
|---|---|
| Image | `joxit/docker-registry-ui:latest` |
| Container | `infra-registry_ui` |
| Networks | `nginx_registry_ui`, `registry_services` |
| URL | `https://registry.bonnybonnybon.xyz` |

Web UI for browsing and managing images in the private registry. Communicates with the registry backend via the `registry_services` internal network. Image deletion is enabled.

---

## DNS & Routing

| Hostname | Visibility | Backend |
|---|---|---|
| `registry.bonnybonnybon.xyz` | Public | registry-ui / registry API |
| `pgadmin.internal.bonnybonnybon.xyz` | Internal | CloudBeaver container |
| `pihole.internal.bonnybonnybon.xyz` | Internal | Pi-hole web UI (host:8080) |

The `*.internal.*` subdomain is intended for LAN-only access. TLS certificates are issued separately for the internal subdomain.

---

## TLS / SSL

| Setting | Value |
|---|---|
| Protocols | TLSv1.2, TLSv1.3 |
| Session cache | 10 MB shared, 1-day timeout |
| Session tickets | Disabled |
| HSTS | `max-age=31536000; includeSubDomains; preload` |
| Ciphers | ECDHE-ECDSA/RSA with AES-128/256-GCM |

Two certificate sets are mounted into nginx:
- `bonnybonnybon.xyz` — used for public-facing services (registry)
- `internal.bonnybonnybon.xyz` — used for internal services (CloudBeaver, pihole)

Certificates are stored in `./infra/certs/` and mounted read-only.

---

## Security

### Request Filtering

- Dotfiles and sensitive filenames are silently dropped (444) via `scanblock.conf`, included in every vhost
- `server_tokens off` hides nginx version
- `X-Powered-By` and `Server` upstream headers are stripped

### Security Headers (global)

| Header | Value |
|---|---|
| `X-Frame-Options` | `SAMEORIGIN` |
| `X-Content-Type-Options` | `nosniff` |
| `Referrer-Policy` | `strict-origin-when-cross-origin` |
| `Permissions-Policy` | geolocation, microphone, camera all denied |
| `Strict-Transport-Security` | 1-year, includeSubDomains, preload |

### Rate Limiting

| Zone | Rate | Burst | Used By |
|---|---|---|---|
| `api_limit` | 10 req/s | 10 | Registry `/v2/` |
| `general_limit` | 30 req/s | 20 | All web UIs |

HTTP 429 is returned on limit breach.

### Registry Auth

Registry access requires htpasswd credentials. The auth file is mounted read-only at `/auth/htpasswd` inside the container.

---

## Observability & Logging

All services use the `json-file` Docker log driver with a **10 MB / 3 file** rotation policy.

Nginx access logs are structured JSON with the following fields:

```
time, request_id, remote_addr, remote_user, request, status,
body_bytes_sent, request_time, upstream_response_time,
upstream_addr, http_referer, http_user_agent, http_x_forwarded_for
```

Logs are written to `/var/log/nginx/access.log` (access) and `/var/log/nginx/error.log` (warn level).

---

## Resource Limits

| Service | CPU Limit | Memory Limit | CPU Reserved | Memory Reserved |
|---|---|---|---|---|
| cloudflared | 1 | 256 MB | 1 | 64 MB |
| nginx | 1 | 256 MB | 1 | 64 MB |
| pihole | 1 | 512 MB | 1 | 256 MB |
| registry | 1 | 256 MB | 0.25 | 32 MB |
| registry-ui | 0.5 | 64 MB | 0.25 | 32 MB |

CloudBeaver is limited to 1 CPU and 768 MB of memory.

---

## Volumes & Persistence

| Volume | Mount | Service | Contents |
|---|---|---|---|
| `registry-data` | `/var/lib/registry` | registry | Docker image layers |
| `database-data` | `/var/lib/postgresql` | database | PostgreSQL data files |
| `cloudbeaver-data` | `/opt/cloudbeaver/workspace` | cloudbeaver | Users, settings, and saved connections |
| `./infra/pihole` | `/etc/pihole` | pihole | Pi-hole config & blocklists |
| `./infra/migration/{postgresql,mariadb}` | `/flyway/sql` | matching Flyway job | Read-only SQL migration scripts |
| `./infra/registry/auth` | `/auth` | registry | htpasswd auth file |
| `./infra/registry/config.yml` | `/etc/docker/registry/config.yml` | registry | Registry config |
| `./infra/nginx/` | `/etc/nginx/` | nginx | Nginx config & vhosts |
| `./infra/certs` | `/etc/letsencrypt/...` | nginx | TLS certificates |

---

## Environment Variables

| Variable | Used By | Description |
|---|---|---|
| `CLOUDFLARED_TOKEN` | cloudflared | Cloudflare tunnel token |
| `POSTGRES_USER` | postgresql, administrator bootstrap job | DB superuser username |
| `POSTGRES_PASSWORD` | postgresql, administrator bootstrap job | Initial DB superuser password; existing volumes retain the stored value |
| `POSTGRES_DB` | database, flyway | Default database name |

Compose reads bootstrap settings from `.env` at the project root. Runtime database
credentials and regular Flyway credentials come from Vault; AppRole identity files
remain in the ignored `infra/vault/private` directory.

---

## HashiCorp Vault

Vault is part of the main infrastructure Compose project but is deliberately isolated from its other services. It uses dedicated isolated links and a `vault-data` volume. Its UI/API is available only to `192.168.1.0/24` through `https://vault.internal.bonnybonnybon.xyz`; Nginx and Prometheus both verify Vault's TLS certificate. Its telemetry endpoint is reachable only by Prometheus over the dedicated `vault_observability` network.

Start it independently:

```sh
docker compose up -d vault
docker compose exec vault sh -c 'VAULT_ADDR=https://127.0.0.1:8200 VAULT_SKIP_VERIFY=true vault operator init'
docker compose exec vault sh -c 'VAULT_ADDR=https://127.0.0.1:8200 VAULT_SKIP_VERIFY=true vault operator unseal'
docker compose exec vault sh -c 'VAULT_ADDR=https://127.0.0.1:8200 VAULT_SKIP_VERIFY=true vault login'
```

Store the initialization keys and root token outside this repository. Access Vault through its TLS-protected internal hostname; do not expose the service directly on a non-local interface.

After initializing and unsealing Vault, enable the persistent file audit device once:

```sh
docker compose exec vault sh -c 'VAULT_ADDR=https://127.0.0.1:8200 VAULT_SKIP_VERIFY=true vault audit enable file file_path=/vault/audit/audit.log'
```

The audit log is stored in the separate `vault-audit` volume. Audit entries include sensitive metadata; do not expose the volume or log file to untrusted services.
