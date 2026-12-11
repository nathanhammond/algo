#!/usr/bin/env bash
# Shared helpers for tests/docker.sh, tests/dreamcompute.sh and tests/perf.sh.
# Sourced, not run. Callers set SUITE (test-26, test-24, dc or perf) before sourcing, and later
# SSH_TARGET (user@host), SSH_PORT, SSH_KEY, KNOWN_HOSTS.

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TESTS="$REPO/tests"
WORK="$TESTS/.work"
# Each suite has its own Docker network, client image and container names (algo-$SUITE-*),
# so one suite never removes or shares another's containers
NET=algo-$SUITE
# The ad-blocking resolver's address (local_adblock_ip in config.cfg)
ADBLOCK_DNS=$(sed -n 's/^local_adblock_ip: *"\{0,1\}\([0-9.]*\)"\{0,1\} *$/\1/p' "$REPO/config.cfg")
CLIENT_IMAGE=algo-$SUITE-client
mkdir -p "$WORK"
# The deploy runs from the repository's own uv environment
unset VIRTUAL_ENV

PASS=0
FAIL=0
FAILED=()

log() { printf '\n== %s\n' "$*"; }

# check NAME COMMAND... : runs COMMAND, records PASS or FAIL
check() {
  local name=$1; shift
  if "$@" >/dev/null 2>&1; then
    echo "PASS $name"; PASS=$((PASS + 1))
  else
    echo "FAIL $name"; FAIL=$((FAIL + 1)); FAILED+=("$name")
  fi
}

summary() {
  echo
  echo "passed=$PASS failed=$FAIL"
  for f in "${FAILED[@]}"; do echo "  failed: $f"; done
  [ "$FAIL" -eq 0 ]
}

# ssh_server COMMAND : runs COMMAND on the server, verifying its saved host key
ssh_server() {
  ssh -i "$SSH_KEY" -p "$SSH_PORT" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=10 \
    -o UserKnownHostsFile="$KNOWN_HOSTS" -o StrictHostKeyChecking=yes -o LogLevel=ERROR \
    "$SSH_TARGET" "$@"
}

# deploy LOG ARGS... : runs the playbook, keeping the output in $WORK/LOG
deploy() {
  local log=$1; shift
  (cd "$REPO" && uv run ansible-playbook main.yml -e @"$TESTS/test-vars.yml" "$@") </dev/null >"$WORK/$log" 2>&1
}

# recap_changed LOG HOST : the changed= count for HOST in LOG's play recap
recap_changed() {
  awk -v h="$2" '/PLAY RECAP/ {r = 1} r && $1 == h {for (i = 1; i <= NF; i++) if ($i ~ /^changed=/) {sub("changed=", "", $i); print $i}}' "$WORK/$1"
}

# changed_tasks LOG : names of the tasks that reported changed
changed_tasks() {
  awk '/^(TASK|RUNNING HANDLER) \[/ {t = $0} /^changed:/ {print t}' "$WORK/$1" | sort -u
}

# Files that must never change across re-runs: keys, the user index, client configs
# snapshot_configs DIR... : checksums of every file in each DIR
snapshot_configs() {
  local d
  for d in "$@"; do (cd "$d" && find . -type f ! -name '*.png' | sort | xargs shasum); done
}

build_client_image() {
  docker build -q -t "$CLIENT_IMAGE" -f "$TESTS/docker/client.Dockerfile" "$TESTS/docker" >/dev/null
}

# ensure_network : creates the suite's network, on NET_SUBNET if set (else Docker picks one),
# with IPv6 on NET_SUBNET6 if set
ensure_network() {
  docker network inspect "$NET" >/dev/null 2>&1 ||
    docker network create ${NET_SUBNET:+--subnet "$NET_SUBNET"} ${NET_SUBNET6:+--ipv6 --subnet "$NET_SUBNET6"} "$NET" >/dev/null
}

# running SUITE : true while a run of SUITE holds its lock
running() {
  local pid
  pid=$(cat "$WORK/$1.lock" 2>/dev/null) && [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null
}

# lock [OTHER_SUITE...] : exits if another run of this suite, or of any OTHER_SUITE, is going.
# Call it before setting the EXIT trap, and call unlock from that trap.
lock() {
  local s
  for s in "$SUITE" "$@"; do
    if running "$s"; then
      echo "A tests/$(suite_script "$s") run (PID $(cat "$WORK/$s.lock")) is in progress; wait for it to finish." >&2
      [ "$s" = "$SUITE" ] || echo "Both use this computer's CPU and network, which would skew the performance figures." >&2
      exit 2
    fi
  done
  echo $$ >"$WORK/$SUITE.lock"
}
unlock() { [ "$(cat "$WORK/$SUITE.lock" 2>/dev/null)" = "$$" ] && rm -f "$WORK/$SUITE.lock"; }
suite_script() { case $1 in test-*) echo "docker.sh --ubuntu ${1#test-}.04" ;; dc) echo dreamcompute.sh ;; perf) echo perf.sh ;; esac; }

# client_up NAME CONF : starts a WireGuard client container using CONF
client_up() {
  docker rm -f "$1" >/dev/null 2>&1
  docker run -d --name "$1" --network "$NET" --privileged "$CLIENT_IMAGE" >/dev/null
  # DNS = would make wg-quick rewrite the container's resolv.conf; dig queries the resolver directly
  grep -v '^DNS' "$2" | docker exec -i "$1" sh -c 'umask 077; cat > /etc/wireguard/wg0.conf && wg-quick up wg0' >/dev/null 2>&1
}

client_down() { docker rm -f "$@" >/dev/null 2>&1; }

# Address of the server's DNS resolver, from a client config
conf_dns() { sed -n 's/^DNS = *\([^, ]*\).*/\1/p' "$1"; }
conf_has_ipv6() { sed -n 's/^Address = //p' "$1" | grep -q ':'; }

# Predicates for check
has_line() { local re=$1; shift; "$@" 2>/dev/null | grep -qE -- "$re"; }
lacks_line() { ! has_line "$@"; }
fails() { ! "$@"; }

# handshake_done CLIENT : waits until traffic flows through CLIENT's tunnel. After a server
# restart, a client whose session is under 2 minutes old (always, with keepalives) keeps
# using it until 15 s pass without a reply, then makes a new handshake.
handshake_done() {
  local deadline=$((SECONDS + 30))
  until docker exec "$1" ping -c1 -W2 1.1.1.1 >/dev/null 2>&1; do
    [ $SECONDS -lt $deadline ] || return 1
  done
  [ "$(docker exec "$1" wg show wg0 latest-handshakes | cut -f2)" -gt 0 ]
}

# tunnel_checks C1 C2 CONF1 [EGRESS_IP] : C1 and C2 are connected clients; CONF1 is C1's config
tunnel_checks() {
  local c1=$1 c2=$2 conf=$3 egress=${4:-} dns c2ip
  dns=$(conf_dns "$conf")
  docker exec "$c2" ping -c2 -W3 1.1.1.1 >/dev/null 2>&1
  check "handshake" handshake_done "$c1"
  check "client sends keepalives every 25 s" has_line '[[:space:]]25$' docker exec "$c1" wg show wg0 persistent-keepalive
  check "internet through the tunnel" docker exec "$c1" curl -s -m 10 -o /dev/null https://1.1.1.1/cdn-cgi/trace
  if [ -n "$egress" ]; then
    check "egress address is the server's ($egress)" has_line "^ip=${egress//./\\.}\$" docker exec "$c1" curl -s -m 10 https://1.1.1.1/cdn-cgi/trace
  fi
  if conf_has_ipv6 "$conf"; then
    check "IPv6 through the tunnel" has_line '^ip=' docker exec "$c1" curl -6 -s -m 10 'https://[2606:4700:4700::1111]/cdn-cgi/trace'
  fi
  check "DNS through dnscrypt-proxy ($dns)" has_line '^[0-9.]+$' docker exec "$c1" dig +short +time=5 +tries=2 @"$dns" example.com
  check "custom record nas.example.test" has_line '^192\.0\.2\.10$' docker exec "$c1" dig +short @"$dns" nas.example.test
  # Only this server's dnscrypt-proxy knows nas.example.test, so getting it from
  # "8.8.8.8" shows the query was answered by dnscrypt-proxy (dns_force_dnscrypt)
  check "DNS sent to other resolvers is answered by dnscrypt-proxy" has_line '^192\.0\.2\.10$' docker exec "$c1" dig +short +time=5 @8.8.8.8 nas.example.test
  check "... over TCP too" has_line '^192\.0\.2\.10$' docker exec "$c1" dig +short +tcp +time=5 @8.8.8.8 nas.example.test
  # Google publishes www.google.com with a 300 s TTL; the second answer comes from
  # dnscrypt-proxy's cache, which must not keep it longer
  docker exec "$c1" dig +short +time=5 @"$dns" www.google.com >/dev/null 2>&1
  check "cached answers keep their TTL (www.google.com, 300 s)" ttl_at_most 300 docker exec "$c1" dig +noall +answer +time=5 @"$dns" www.google.com A
  check "DNS over TCP works" has_line '^[0-9.]+$' docker exec "$c1" dig +short +tcp +time=5 @"$dns" example.com
  # 2.5 KB: too large for UDP, so dig retries over TCP (dnscrypt-proxy drops answers over 4 KB)
  check "answers too large for UDP arrive (TXT cloudflare.com)" has_line 'ANSWER: [1-9]' docker exec "$c1" dig +time=5 @"$dns" TXT cloudflare.com
  # The ad-blocking resolver, which clients choose by hand. doubleclick.net is in the
  # StevenBlack list; its blocked answer (an HINFO record, no address) also shows the
  # query was not redirected to the unfiltered resolver.
  check "the ad-blocking resolver blocks doubleclick.net ($ADBLOCK_DNS)" has_line 'locally blocked' docker exec "$c1" dig +short +time=5 @"$ADBLOCK_DNS" doubleclick.net A
  check "... which the unfiltered resolver answers" has_line '^[0-9.]+$' docker exec "$c1" dig +short +time=5 @"$dns" doubleclick.net A
  check "the ad-blocking resolver answers other names (example.com)" has_line '^[0-9.]+$' docker exec "$c1" dig +short +time=5 @"$ADBLOCK_DNS" example.com A
  check "the ad-blocking resolver answers dns_records (nas.example.test)" has_line '^192\.0\.2\.10$' docker exec "$c1" dig +short +time=5 @"$ADBLOCK_DNS" nas.example.test
  check "custom record is exact-match only" lacks_line '^192\.0\.2\.10$' docker exec "$c1" dig +short @"$dns" x.nas.example.test
  # sslip.io names resolve to the address they spell out
  check "DNS answers with private addresses are blocked" lacks_line '^10\.1\.2\.3$' docker exec "$c1" dig +short +time=5 @"$dns" 10-1-2-3.sslip.io
  check "DNS answers with CGNAT addresses are blocked" lacks_line '^100\.64\.1\.2$' docker exec "$c1" dig +short +time=5 @"$dns" 100-64-1-2.sslip.io
  check "public names still resolve (sslip.io)" has_line '^1\.2\.3\.4$' docker exec "$c1" dig +short +time=5 @"$dns" 1-2-3-4.sslip.io
  c2ip=$(docker exec "$c2" sh -c "ip -4 -br addr show wg0 | awk '{print \$3}' | cut -d/ -f1")
  check "client-to-client traffic is blocked ($c2ip)" fails docker exec "$c1" ping -c2 -W2 "$c2ip"
  check "metadata service is blocked" fails docker exec "$c1" curl -s -m 5 http://169.254.169.254/
}

# ttl_at_most SECONDS COMMAND... : COMMAND prints dig answer lines, all with TTLs of at most SECONDS
ttl_at_most() {
  local max=$1 out; shift
  out=$("$@" 2>/dev/null) && [ -n "$out" ] && awk -v m="$max" '$2 > m {bad = 1} END {exit bad}' <<<"$out"
}

SERVER_STATE=""
# state KEY : a value from the last server_checks inspection
state() { awk -v k="$1" '$1 == k {$1 = ""; sub(/^ /, ""); print}' <<<"$SERVER_STATE"; }
state_is() { [ "$(state "$1")" = "$2" ]; }
service_active() { [ "$(awk -v u="$1" '$1 == "active" && $2 == u {print $3}' <<<"$SERVER_STATE")" = active ]; }

# server_checks USERS : USERS is the number of users the server should have
server_checks() {
  local users=$1 u
  SERVER_STATE=$(ssh_server 'sudo bash -s' <<'REMOTE'
for u in wg-quick@wg0 dnscrypt-proxy.socket dnscrypt-proxy dnscrypt-proxy-adblock.socket dnscrypt-proxy-adblock netfilter-persistent rsyslog cron algo-check-initrd; do
  echo "active $u $(systemctl is-active "$u")"
done
echo "failed_units $(systemctl --failed --no-legend | wc -l)"
echo "fwupd $(systemctl is-enabled fwupd.service fwupd-refresh.timer 2>/dev/null | tr '\n' ' ')"
echo "failed_names $(systemctl --failed --no-legend --plain | awk '{print $1}' | tr '\n' ' ')"
echo "peers $(wg show wg0 peers | wc -l)"
echo "backend $(iptables -V)"
echo "legacy_rules $(iptables-legacy-save 2>/dev/null | grep -c '^-A')"
echo "input_policy $(iptables -S INPUT | head -1)"
echo "dns_rule $(iptables -S INPUT | grep -c -- '-i wg0 .*--dport 53')"
echo "rp_filter $(sysctl -n net.ipv4.conf.all.rp_filter)"
echo "ip_forward $(sysctl -n net.ipv4.ip_forward)"
echo "reboot $(apt-config dump | sed -n 's/^Unattended-Upgrade::Automatic-Reboot "\(.*\)";/\1/p')"
echo "reboot_time $(apt-config dump | sed -n 's/^Unattended-Upgrade::Automatic-Reboot-Time "\(.*\)";/\1/p')"
echo "query_log_lines $(cat /var/log/dnscrypt-proxy/query.log /var/log/dnscrypt-proxy/nx.log 2>/dev/null | wc -l)"
echo "rsyslog $(rsyslogd -N1 >/dev/null 2>&1 && echo valid || echo invalid)"
# A dry run of the forced rotation the daily privacy cleanup does
echo "rotated_login_logs $(logrotate -d -f /etc/logrotate.conf 2>&1 | grep -cE '^considering log /var/log/[bw]tmp$')"
echo "bashrc_blocks $(grep -c 'BEGIN ALGO: disable bash history' /root/.bashrc)"
echo "blocked_names $(wc -l </etc/dnscrypt-proxy/blacklist.txt 2>/dev/null)"
echo "adblock_cron $(crontab -l 2>/dev/null | grep -c '/usr/local/sbin/adblock.sh')"
# Only dnscrypt-proxy knows dns_records names, so this answer shows the server's own
# lookups (through /etc/resolv.conf and systemd-resolved) go through it
echo "own_dns $(getent ahostsv4 nas.example.test | awk 'NR == 1 {print $1}')"
if command -v tcpdump >/dev/null; then
  iface=$(ip -4 route show default | awk '{print $5; exit}')
  # Stopped 2 s after the lookup; -l writes a captured packet out at once
  tcpdump -l -ni "$iface" -c 1 'port 53' >/tmp/algo-dns-leak 2>/dev/null &
  capture=$!
  sleep 2
  getent hosts "algo-leak-$RANDOM$RANDOM.example.org" >/dev/null
  sleep 2
  kill "$capture" 2>/dev/null
  wait
  echo "plain_dns_packets $(grep -c . /tmp/algo-dns-leak)"
  echo "plain_dns_sample $(head -1 /tmp/algo-dns-leak)"
  rm -f /tmp/algo-dns-leak
fi
echo "x11 $(sshd -T 2>/dev/null | sed -n 's/^x11forwarding //p')"
echo "userdata_private_keys $(grep -c 'PRIVATE KEY' /var/lib/cloud/instance/user-data.txt 2>/dev/null)"
echo "apparmor_dnscrypt $(aa-status 2>/dev/null | sed -n '/in enforce mode/,/in complain mode/p' | grep -c dnscrypt-proxy)"
REMOTE
)
  for u in wg-quick@wg0 dnscrypt-proxy.socket dnscrypt-proxy dnscrypt-proxy-adblock.socket dnscrypt-proxy-adblock netfilter-persistent rsyslog cron algo-check-initrd; do
    check "service $u is active" service_active "$u"
  done
  check "no failed systemd units" state_is failed_units 0
  state_is failed_units 0 || echo "    failed: $(state failed_names)"
  check "fwupd is masked" state_is fwupd "masked masked"
  check "WireGuard has $users peers" state_is peers "$users"
  check "iptables uses the nftables backend" has_line nf_tables state backend
  check "no rules in the legacy iptables tables" state_is legacy_rules 0
  check "INPUT drops by default" state_is input_policy "-P INPUT DROP"
  check "DNS (UDP and TCP) to both resolvers is accepted only from wg0" state_is dns_rule 4
  check "the ad-blocking list is loaded (over 10,000 names)" has_line '^[0-9]{5,}$' state blocked_names
  check "the ad-blocking list is updated daily" state_is adblock_cron 1
  check "strict reverse-path filtering" state_is rp_filter 1
  check "IP forwarding is on" state_is ip_forward 1
  check "automatic reboots are on" state_is reboot true
  check "automatic reboots at 21:00 UTC" state_is reboot_time 21:00
  check "dnscrypt-proxy has logged no queries" state_is query_log_lines 0
  check "rsyslog configuration is valid" state_is rsyslog valid
  check "bash history settings appear once" state_is bashrc_blocks 1
  check "logrotate never rotates wtmp or btmp" state_is rotated_login_logs 0
  check "the server's own lookups go through dnscrypt-proxy" state_is own_dns 192.0.2.10
  if [ "${CLOUD:-false}" = true ]; then
    check "X11 forwarding is off" state_is x11 no
    check "AppArmor enforces dnscrypt-proxy" fails state_is apparmor_dnscrypt 0
    check "no private key was sent in user data" state_is userdata_private_keys 0
    check "the server's own lookups send no plain DNS" state_is plain_dns_packets 0
    state_is plain_dns_packets 0 || echo "    sent: $(state plain_dns_sample)"
  fi
}

# wait_for_ssh SECONDS : waits until the server accepts SSH again
wait_for_ssh() {
  local deadline=$((SECONDS + $1))
  while [ $SECONDS -lt $deadline ]; do
    ssh_server true 2>/dev/null && return 0
    sleep 5
  done
  return 1
}

# Changes a re-run may make that come from outside the playbook: updates
# installed since the last run can leave a reboot pending.
ALLOWED_CHANGES='common : Reboot if updates need it|common : Wait until the server becomes ready'

# daily_cleanup_checks : runs the privacy role's daily cleanup, as cron does at 02:30.
# Called before a re-run, which must then still change nothing.
daily_cleanup_checks() {
  local out
  out=$(ssh_server 'sudo bash -s' <<'REMOTE'
head -c 384 /dev/urandom >>/var/log/wtmp
head -c 384 /dev/urandom >>/var/log/btmp
/usr/local/bin/privacy-auto-cleanup.sh && echo "cleanup ok"
stat -c '%n %s %a %U:%G' /var/log/wtmp /var/log/btmp
REMOTE
)
  check "the daily privacy cleanup succeeds" has_line '^cleanup ok$' echo "$out"
  check "the daily cleanup empties wtmp" has_line '^/var/log/wtmp 0 664 root:utmp$' echo "$out"
  check "the daily cleanup empties btmp" has_line '^/var/log/btmp 0 660 root:utmp$' echo "$out"
}

# idempotency_checks LOG HOST SNAPSHOT DIR... : after a re-run; SNAPSHOT is snapshot_configs DIR...
idempotency_checks() {
  local log=$1 host=$2 snapshot=$3 changed unexpected
  shift 3
  changed=$(recap_changed "$log" "$host")
  # Tasks on localhost (adding the server to the inventory) always report changed
  unexpected=$(changed_tasks "$log" | grep -v -E "Add the server to an inventory group|Additional variables for the server|$ALLOWED_CHANGES")
  check "re-run succeeded" grep -qE "^$host +:.* failed=0 " "$WORK/$log"
  check "re-run changed nothing on the server (changed=$changed)" test -z "$unexpected"
  changed_tasks "$log" | grep -E "$ALLOWED_CHANGES" | sed 's/^/    allowed: /'
  [ -z "$unexpected" ] || while read -r t; do echo "    changed: $t"; done <<<"$unexpected"
  check "keys, user index and client configs are unchanged" diff <(snapshot_configs "$@") "$snapshot"
  check "re-run verified the saved host key" fails grep -q 'No SSH host key is saved' "$WORK/$log"
}
