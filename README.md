# Algo VPN (WireGuard on DreamCompute)

A trimmed fork of [Algo VPN](https://github.com/trailofbits/algo). It creates an Ubuntu 26.04
server on DreamHost DreamCompute (OpenStack) and runs a WireGuard VPN on it, with encrypted DNS
from dnscrypt-proxy. IPsec, SSH tunneling, and the other cloud providers have been removed.

## Requirements

On your computer:

- [uv](https://docs.astral.sh/uv/): `brew install uv`
- WireGuard tools, which create the keys: `brew install wireguard-tools`
- Your DreamCompute openrc file, from the dashboard under Project > API Access

### Ubuntu 26.04 image

DreamCompute's newest public image is Ubuntu 24.04, so `config.cfg` names a private image,
`Ubuntu-26.04-cloudimg`, made once from Canonical's cloud image. DreamCompute stores images as raw:

```bash
brew install qemu
curl -LO https://cloud-images.ubuntu.com/releases/resolute/release/ubuntu-26.04-server-cloudimg-amd64.img
curl -LO https://cloud-images.ubuntu.com/releases/resolute/release/SHA256SUMS
shasum -a 256 -c SHA256SUMS --ignore-missing
qemu-img convert -O raw ubuntu-26.04-server-cloudimg-amd64.img ubuntu-26.04.raw
source ./<project>-openrc.sh
uvx --from python-openstackclient openstack image create --private --disk-format raw \
  --container-format bare --min-disk 4 --file ubuntu-26.04.raw Ubuntu-26.04-cloudimg
```

To use DreamHost's image instead, set `cloud_providers.openstack.image: Ubuntu-24.04`.

## Configure

Edit `config.cfg`:

```yaml
users:
  - phone
  - laptop

provider: openstack
server_name: vpn

endpoint_hostname: vpn.example.com

dns_records:
  nas.example.com: 192.168.1.10
```

`provider: openstack` skips the provider prompt. The other two settings are optional:

- `endpoint_hostname`: client configs connect to this name instead of the server's IP address.
  If its DNS is on Cloudflare, Algo manages the A record (see below). Otherwise point the record
  at the server yourself; each run reports whether the name resolves to that server. Destroy
  always needs the Cloudflare token when this is set.
- `dns_records`: VPN clients that look up exactly that name get that address, and subdomains are
  not matched.

### Cloudflare DNS for `endpoint_hostname`

Create a Cloudflare API token with **Zone:Read** and **DNS:Edit** for the hostname's zone, then
export it before running Algo:

```bash
export CLOUDFLARE_API_TOKEN=...
```

After a server is configured, Algo points the hostname's A record at it, as DNS only (Cloudflare's
proxy can't carry WireGuard) with a 60-second TTL. It does this when the record is missing or
already points to that server, or when it points to an address that no current server in the
project uses (such as a destroyed server). It never takes the name away from another existing
server; use `switch-dns` for that.

## Switch to another server

Deploy the new server with a different `server_name`, then point the hostname at it:

```bash
./algo switch-dns <server-name>
```

Every server uses the same WireGuard keys and user list, from `configs/default/wireguard/.pki`
(`wireguard_shared_pki` in `config.cfg`): each device's keys and address, and one server key
pair. With `endpoint_hostname` set, the new server's client configs are the ones devices already
have, so they move over when the hostname does. Without a Cloudflare token, change the A record
yourself instead. With `wireguard_shared_pki` empty, each server has its own keys in
`configs/<server-ip>/wireguard/.pki`, and each device needs the new server's config.

## Deploy

```bash
source ./<project>-openrc.sh
./algo
```

This creates the security group and server, then configures it. Client configs end up in
`configs/<server-ip>/wireguard/`. Each user gets a `.conf` file and a `.png` QR code for the
WireGuard app.

## Add or remove users

Edit `users` in `config.cfg` and run `./algo` again. The existing server is found by
`server_name` and reused. Existing users keep their keys and addresses, and their client configs
don't change. Removed users lose access.

Keep `configs/`: it holds the keys. The layout matches upstream Algo, so a `configs/` folder from
an upstream deployment (including `algo.pem`) works here too.

## SSH into the server

```bash
ssh -i configs/algo.pem -p 4160 -o UserKnownHostsFile=configs/<server-ip>/known_hosts algo@<server-ip>
```

`configs/<server-ip>/known_hosts` holds the server's SSH host key, and every run checks it. A new
DreamCompute server makes its own key and writes the public half to its console, which the
deploy reads through the OpenStack API before connecting; the private key never leaves the
server. For other servers the first run saves the key it is shown. If you rebuild a server at the same address,
delete that file so the next run saves the new key.

## Flush the DNS cache

```bash
./algo flush-dns                # the server named server_name (needs the OpenStack credentials)
./algo flush-dns 203.0.113.10   # or any deployed server, by its IPv4 address
```

The server's resolvers keep answers only as long as their TTLs say, so a changed record reaches
devices by itself. This empties their caches at once instead, by restarting both dnscrypt-proxy
services (DNS keeps working while they restart) and flushing systemd-resolved's. Devices
and browsers keep caches of their own.

## Destroy

```bash
./algo destroy
```

This deletes the server named `server_name` and its security group after asking for confirmation.
Its configs are kept, moved from `configs/<ip>` to `configs/<server_name>-deleted-<date>`, so a new
server that gets the same address is not checked against the old one's host key. When
`endpoint_hostname` is set, it first deletes the hostname's A record
if that record points at the server, so the name never points at a server that no longer exists. A
record pointing at another server is left alone. This needs `CLOUDFLARE_API_TOKEN`; without it,
destroy stops before deleting anything.

## Deploy to an existing Ubuntu server

```bash
./algo -e "provider=local server=<ip> endpoint=<ip> ssh_user=<user> local_install_confirmed=true"
```

This replaces the server's firewall rules, so only use it on a server dedicated to the VPN.

## What runs on the server

- **WireGuard** on UDP `wireguard_port`
- **dnscrypt-proxy** on a private address on `lo` (`local_service_ip`, 10.10.10.10), reachable only through
  the VPN. It forwards to `dnscrypt_servers` over DNSCrypt/DoH, never logs queries, and answers
  `dns_records`. With `dns_force_dnscrypt` (the default), it also answers DNS that devices send
  to any other resolver, so no plain DNS query leaves the server. The server's own lookups
  (updates, time servers) go through dnscrypt-proxy too, rather than to the DNS servers its
  network provides. dnscrypt-proxy itself uses `dns_servers` only at startup, for its resolver
  list and server names.
- **An ad-blocking resolver** at `local_adblock_ip` (10.10.10.11), which devices opt into: in the
  WireGuard app, change the tunnel's DNS from 10.10.10.10 to 10.10.10.11. It blocks the names in
  `adblock_lists` (StevenBlack's hosts list, refreshed daily) and sends everything else to the
  unfiltered resolver, so `dns_records` and the encrypted upstream servers are the same.
- **iptables** (nftables backend) allows only SSH, WireGuard, and ping. It also blocks
  client-to-client traffic, the cloud metadata service, and SMB/NetBIOS.
- **Privacy settings:** short log retention, VPN messages filtered from syslog, shell history
  cleared, and daily cleanup.
- **unattended-upgrades** installs security updates automatically and, when one needs it,
  reboots at 21:00 UTC (`unattended_reboot` in `config.cfg`). Before any reboot, each kernel's
  initrd is checked and rebuilt if it was written incomplete, since the server cannot boot it.

## Tests and performance

`tests/docker.sh` and `tests/dreamcompute.sh` deploy a server and check it end to end:
connectivity through real WireGuard clients, idempotent re-runs, user changes and reboot
survival. `tests/perf.sh` measures what limits VPN speed on a server and whether a change would
help. See [tests/README.md](tests/README.md).

## License

GNU Affero General Public License v3.0; see [LICENSE](LICENSE).
