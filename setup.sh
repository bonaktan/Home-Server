#!/usr/bin/env bash
# Provision the documented Debian 13 home-server host. Static files live in bootstrap/.
set -euo pipefail

repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
config_dir="$repo_dir/bootstrap"
admin=${SUDO_USER:-bonny}
ssh_key_file=
wifi_config=
tailscale_key_file=
certbot_credentials=

usage() {
    cat <<'USAGE'
Usage: sudo bash setup.sh [--admin USER] [--ssh-key FILE]
                         [--wifi-config FILE] [--tailscale-key-file FILE]
                         [--certbot-credentials FILE]

Provision a Debian 13 amd64 host using the production configuration.
Existing authorized_keys and Wi-Fi credentials are preserved unless a file is supplied.
Tailscale enrollment is optional if no auth-key file is provided.
Network, SSH, firewall, and boot changes take effect at a planned reboot.
USAGE
}

while (($#)); do
    case "$1" in
        --admin|--ssh-key|--wifi-config|--tailscale-key-file|--certbot-credentials)
            [[ $# -ge 2 && -n $2 ]] || { usage >&2; exit 2; }
            case "$1" in
                --admin) admin=$2 ;;
                --ssh-key) ssh_key_file=$2 ;;
                --wifi-config) wifi_config=$2 ;;
                --tailscale-key-file) tailscale_key_file=$2 ;;
                --certbot-credentials) certbot_credentials=$2 ;;
            esac
            shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done

[[ $(id -u) -eq 0 ]] || { echo "Run as root." >&2; exit 1; }
. /etc/os-release
[[ ${ID:-} == debian && ${VERSION_CODENAME:-} == trixie && $(dpkg --print-architecture) == amd64 ]] ||
    { echo "This bootstrap targets Debian 13 (trixie), amd64." >&2; exit 1; }

[[ $admin != root ]] && getent passwd "$admin" >/dev/null ||
    { echo "Create the non-root administration account before bootstrapping." >&2; exit 1; }
admin_home=$(getent passwd "$admin" | cut -d: -f6)
admin_group=$(id -gn "$admin")
for input in "$ssh_key_file" "$wifi_config" "$tailscale_key_file" "$certbot_credentials"; do
    [[ -z $input || -s $input ]] || { echo "Input file missing or empty: $input" >&2; exit 1; }
done
if [[ -z $ssh_key_file && ! -s "$admin_home/.ssh/authorized_keys" ]]; then
    echo "Provide --ssh-key FILE with an authorized public key before disabling password login." >&2
    exit 1
fi
if [[ -z $wifi_config && ! -s /etc/wpa_supplicant/wpa_supplicant.conf ]]; then
    echo "Provide --wifi-config FILE with the protected Wi-Fi configuration for wlp1s0." >&2
    exit 1
fi
backup_dir=$(mktemp -d /root/home-server-bootstrap.XXXXXX)
log() { printf '\n=== %s ===\n' "$*"; }
save_original() {
    local dest=$1
    if [[ -e $dest || -L $dest ]]; then
        mkdir -p "$backup_dir$(dirname "$dest")"
        cp -a -- "$dest" "$backup_dir$dest"
    fi
}
install_config() {
    local rel=$1 mode=${2:-0644} dest="/$1"
    if [[ -f $dest ]] && cmp -s "$config_dir/$rel" "$dest"; then
        chown root:root "$dest"
        chmod "$mode" "$dest"
        return
    fi
    save_original "$dest"
    install -D -o root -g root -m "$mode" "$config_dir/$rel" "$dest"
}

export DEBIAN_FRONTEND=noninteractive

log "Install Debian packages"
install_config etc/apt/sources.list
# Debian installations may initially use a deb822 file for the same archives.
if [[ -f /etc/apt/sources.list.d/debian.sources ]]; then
    save_original /etc/apt/sources.list.d/debian.sources
    mv /etc/apt/sources.list.d/debian.sources /etc/apt/sources.list.d/debian.sources.disabled
fi
apt-get update
debconf-set-selections "$config_dir/debconf/netfilter-persistent.conf"
mapfile -t base_packages < "$config_dir/packages/base.txt"
apt-get install -y "${base_packages[@]}"
if [[ -n $ssh_key_file ]]; then
    if grep -q "^-----BEGIN .*PRIVATE KEY-----" "$ssh_key_file"; then
        echo "Provide a public key, not a private key." >&2
        exit 1
    fi
    ssh-keygen -lf "$ssh_key_file" >/dev/null
else
    ssh-keygen -lf "$admin_home/.ssh/authorized_keys" >/dev/null
fi

log "Install signed Docker, Tailscale and Azlux repositories"
install -d -m 0755 /etc/apt/keyrings /usr/share/keyrings
curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
curl -fsSL https://pkgs.tailscale.com/stable/debian/trixie.noarmor.gpg -o /usr/share/keyrings/tailscale-archive-keyring.gpg
curl -fsSL https://azlux.fr/repo.gpg.key | gpg --batch --yes --dearmor -o /usr/share/keyrings/azlux-archive-keyring.gpg
chmod 0644 /etc/apt/keyrings/docker.asc /usr/share/keyrings/{tailscale,azlux}-archive-keyring.gpg
for source_file in docker.sources tailscale.list azlux.list; do
    install_config "etc/apt/sources.list.d/$source_file"
done
# Configure the Docker default before package installation starts its daemon.
install_config etc/docker/daemon.json
apt-get update
mapfile -t external_packages < "$config_dir/packages/external.txt"
apt-get install -y "${external_packages[@]}"
usermod -aG sudo,docker "$admin"

log "Install documented host configuration"
while IFS= read -r -d '' source_file; do
    rel=${source_file#"$config_dir/"}
    case "$rel" in
        etc/apt/sources.list|etc/apt/sources.list.d/*|etc/docker/daemon.json|etc/cron.d/home-server-certbot) continue ;;
        etc/update-motd.d/*) install_config "$rel" 0755 ;;
        etc/iptables/*) install_config "$rel" 0600 ;;
        *) install_config "$rel" ;;
    esac
done < <(find "$config_dir/etc" -type f -print0 | sort -z)

if [[ -n $wifi_config && ! $wifi_config -ef /etc/wpa_supplicant/wpa_supplicant.conf ]]; then
    save_original /etc/wpa_supplicant/wpa_supplicant.conf
    install -D -o root -g root -m 0600 "$wifi_config" /etc/wpa_supplicant/wpa_supplicant.conf
fi
chown root:root /etc/wpa_supplicant/wpa_supplicant.conf
chmod 0600 /etc/wpa_supplicant/wpa_supplicant.conf

# Replace the obsolete custom APT hook with apt-listchanges' native logging.
if [[ -f /etc/apt/apt.conf.d/05listchanges-redirect ]]; then
    save_original /etc/apt/apt.conf.d/05listchanges-redirect
    mv /etc/apt/apt.conf.d/05listchanges-redirect /etc/apt/apt.conf.d/05listchanges-redirect.disabled
fi
touch /var/log/apt-listchanges-since-login.log
chmod 0644 /var/log/apt-listchanges-since-login.log
if ! grep -q 'pam_motd.so.*motd=/run/motd.dynamic' /etc/pam.d/sshd; then
    save_original /etc/pam.d/sshd
    cat "$config_dir/pam/sshd-motd.conf" >> /etc/pam.d/sshd
fi

log "Install administration SSH key and validate OpenSSH"
install -d -o "$admin" -g "$admin_group" -m 0700 "$admin_home/.ssh"
touch "$admin_home/.ssh/authorized_keys"
if [[ -n $ssh_key_file ]]; then
    while IFS= read -r key || [[ -n $key ]]; do
        [[ -z $key ]] && continue
        grep -Fxq -- "$key" "$admin_home/.ssh/authorized_keys" ||
            printf '%s\n' "$key" >> "$admin_home/.ssh/authorized_keys"
    done < "$ssh_key_file"
fi
chown "$admin:$admin_group" "$admin_home/.ssh/authorized_keys"
chmod 0600 "$admin_home/.ssh/authorized_keys"
ssh-keygen -lf "$admin_home/.ssh/authorized_keys" >/dev/null
install -d -m 0755 /run/sshd
sshd -t
effective=$(sshd -T)
for setting in 'port 5022' 'permitrootlogin no' 'passwordauthentication no' 'kbdinteractiveauthentication no' 'pubkeyauthentication yes' 'allowagentforwarding no' 'x11forwarding no'; do
    grep -Fxq "$setting" <<< "$effective" ||
        { echo "Conflicting SSH configuration: expected $setting" >&2; exit 1; }
done
[[ $(awk '$1 == "port" {print $2}' <<< "$effective" | sort -u) == 5022 ]] ||
    { echo "Remove conflicting SSH Port directives before reboot." >&2; exit 1; }

log "Validate boot-time firewall and kernel configuration"
iptables-restore --test /etc/iptables/rules.v4
ip6tables-restore --test /etc/iptables/rules.v6
# Never flush Docker or Tailscale's live rules. Netfilter-persistent restores
# the static files at boot; Docker recreates its chains afterwards.
systemctl disable nftables.service
systemctl enable netfilter-persistent.service
update-grub

log "Configure resolver, mail and boot-time services"
# Avoid restarting physical networking or SSH during a remote provisioning session.
systemctl enable networking.service systemd-resolved.service systemd-timesyncd.service \
    ssh.service fail2ban.service apparmor.service unattended-upgrades.service \
    cron.service exim4.service docker.service tailscaled.service fstrim.timer
# Apply the independent upstream resolver before the remaining package downloads.
systemctl restart systemd-resolved.service
save_original /etc/resolv.conf
ln -sfn /run/systemd/resolve/resolv.conf /etc/resolv.conf
update-exim4.conf
timedatectl set-timezone Asia/Manila

log "Provision the administrator shell"
if [[ ! -d "$admin_home/.oh-my-zsh" ]]; then
    runuser -u "$admin" -- git clone --depth 1 https://github.com/ohmyzsh/ohmyzsh.git "$admin_home/.oh-my-zsh"
fi
custom="$admin_home/.oh-my-zsh/custom/plugins"
if [[ ! -d "$custom/zsh-autosuggestions" ]]; then
    runuser -u "$admin" -- git clone --depth 1 https://github.com/zsh-users/zsh-autosuggestions.git "$custom/zsh-autosuggestions"
fi
if [[ ! -d "$custom/zsh-syntax-highlighting" ]]; then
    runuser -u "$admin" -- git clone --depth 1 https://github.com/zsh-users/zsh-syntax-highlighting.git "$custom/zsh-syntax-highlighting"
fi
if [[ ! -e "$admin_home/.zshrc" ]]; then
    install -o "$admin" -g "$admin_group" -m 0644 "$config_dir/user/zshrc" "$admin_home/.zshrc"
fi
chsh -s "$(command -v zsh)" "$admin"

log "Install documented Certbot tooling"
if [[ ! -x /opt/certbot/bin/python ]]; then
    python3 -m venv /opt/certbot
fi
/opt/certbot/bin/python -m pip install -r "$config_dir/packages/certbot.txt"
ln -sfn /opt/certbot/bin/certbot /usr/local/bin/certbot
install -d -o root -g root -m 0700 /opt/certbot/etc
if [[ -n $certbot_credentials && ! $certbot_credentials -ef /opt/certbot/etc/credentials ]]; then
    save_original /opt/certbot/etc/credentials
    install -o root -g root -m 0600 "$certbot_credentials" /opt/certbot/etc/credentials
fi
if [[ -f /opt/certbot/etc/credentials ]]; then
    chown root:root /opt/certbot/etc/credentials
    chmod 0600 /opt/certbot/etc/credentials
fi
# The existing production host already has this renewal schedule in root's crontab.
if ! crontab -l 2>/dev/null | grep -E '^[[:space:]]*0[[:space:]]+3,15[[:space:]]+\*[[:space:]]+\*[[:space:]]+\*[[:space:]]+/usr/local/bin/certbot renew' >/dev/null; then
    install_config etc/cron.d/home-server-certbot
elif [[ -f /etc/cron.d/home-server-certbot ]]; then
    save_original /etc/cron.d/home-server-certbot
    mv /etc/cron.d/home-server-certbot /etc/cron.d/home-server-certbot.disabled
fi

log "Tailscale enrollment"
systemctl start tailscaled.service
if tailscale status --json | python3 -c 'import json,sys; sys.exit(json.load(sys.stdin).get("BackendState") != "Running")'; then
    tailscale set --accept-dns=false --accept-routes=false --ssh=false
elif [[ -n $tailscale_key_file ]]; then
    tailscale up --auth-key="file:$tailscale_key_file" --accept-dns=false --accept-routes=false --ssh=false
else
    echo "Tailscale not enrolled; provide a protected auth-key file or enroll separately."
fi

log "Bootstrap staged"
printf 'Original configuration backups: %s\n' "$backup_dir"
echo "Reboot with physical console access, then verify SSH on port 5022, DNS and both firewall families."
echo "Restore Wi-Fi, TLS, application state and secrets from protected recovery material as appropriate."
echo "Use the production Compose override; review bootstrap/README.md and infra/network/README.md before deploying."
