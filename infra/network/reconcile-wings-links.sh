#!/bin/sh
# Reattach infrastructure links after Wings recreates a server container.
set -eu

manifest=${1:-"$(dirname "$0")/wings-links.tsv"}
status=0

while read -r server network alias extra; do
    case "$server" in ''|\#*) continue ;; esac
    if [ -z "$network" ] || [ -z "$alias" ] || [ -n "$extra" ]; then
        echo "Invalid Wings link entry for $server" >&2
        status=1
        continue
    fi

    # A stopped or absent server will be reconciled when it next starts.
    identity=$(docker inspect --type container --format '{{.Id}} {{.State.Running}} {{index .Config.Labels "Service"}} {{index .Config.Labels "ContainerType"}}' "$server" 2>/dev/null) || continue
    set -- $identity
    container_id=$1
    [ "$2" = true ] || continue
    if [ "${3:-}" != Pterodactyl ] || [ "${4:-}" != server_process ]; then
        echo "Refusing infrastructure link for non-Wings container $server" >&2
        status=1
        continue
    fi

    # Only attach to a gatewayless /31. A second existing peer means the link
    # is already full; let Docker reject the operation rather than evict it.
    network_info=$(docker network inspect --format '{{.Internal}} {{index .Options "com.docker.network.bridge.gateway_mode_ipv4"}} {{range .IPAM.Config}}{{.Subnet}}{{end}}' "$network" 2>/dev/null) || continue
    case "$network_info" in
        'true isolated '*/31) ;;
        *)
            echo "Refusing non-isolated point-to-point network $network" >&2
            status=1
            continue ;;
    esac

    if docker inspect --type container --format '{{range $name, $settings := .NetworkSettings.Networks}}{{println $name}}{{end}}' "$container_id" | grep -Fxq "$network"; then
        continue
    fi
    if ! docker network connect --alias "$alias" "$network" "$container_id"; then
        echo "Could not attach $server to $network; retrying on next run" >&2
        status=1
    fi
done < "$manifest"

exit "$status"
