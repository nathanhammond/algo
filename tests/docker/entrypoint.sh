#!/bin/sh
# Authorizes the test's SSH key (passed in TEST_SSH_PUBLIC_KEY), moves sshd to
# TEST_SSH_PORT (each Ubuntu version's suite has its own), points resolv.conf at
# systemd-resolved, then boots systemd. It runs again when the server reboots.
set -e
sed -i "s/^Port .*/Port ${TEST_SSH_PORT:-4160}/" /etc/ssh/sshd_config
printf '%s\n' "$TEST_SSH_PUBLIC_KEY" > /home/algo/.ssh/authorized_keys
chown algo:algo /home/algo/.ssh/authorized_keys
chmod 0600 /home/algo/.ssh/authorized_keys
# Docker points resolv.conf at its own DNS, which needs NAT rules that the VPN's
# firewall replaces, and writes it again at every start; a real server resolves
# through systemd-resolved instead.
printf 'nameserver 127.0.0.53\noptions edns0 trust-ad\n' > /etc/resolv.conf
exec /sbin/init
