#!/usr/bin/env bash
# Reads the output of an Ansible run (file argument, or stdin) and, for each Pi
# that was UNREACHABLE, says in plain words why and what to do. `make ping` calls
# it when a Pi doesn't answer. Works with macOS's bash 3.2 and BSD tools.
set -euo pipefail

out=$(cat "${1:-/dev/stdin}")
user=$(sed -n 's/^ansible_user: *//p' "$(dirname "$0")/../ansible/inventory/group_vars/pis.yml" 2>/dev/null)
user=${user:-admin}

# hosts PATTERN: the Pis whose UNREACHABLE message matches PATTERN.
hosts() {
  printf '%s\n' "$out" | grep 'UNREACHABLE!' | grep -E "$1" \
    | sed 's/^\([^ |]*\) *|.*/\1/' | sort -u | tr '\n' ' '; true
}

dns=$(hosts 'Could not resolve hostname|nodename nor servname|Name or service not known')
key=$(hosts 'Permission denied \(publickey')
hostkey=$(hosts 'Host key verification failed|REMOTE HOST IDENTIFICATION HAS CHANGED')
down=$(hosts 'timed out|No route to host|Connection refused|Network is unreachable')
shown=0

if [[ -n $dns ]]; then
  shown=1
  echo
  echo "This computer can't find these Pis by name: $dns"
  echo "  (Ansible tries the LAN name first, then the tailnet name; neither resolved.)"
  echo "  - At home: check the router's DNS knows the LAN name: ping -c1 ${dns%% *}.home.arpa"
  echo "    If not, set ansible_host to the Pi's IP in ansible/inventory/hosts.yml."
  echo "  - Away from home: install Tailscale on this computer, log in to the same tailnet,"
  echo "    and turn on 'Use Tailscale DNS' (MagicDNS). Check with: tailscale status"
fi
if [[ -n $key ]]; then
  shown=1
  echo
  echo "These Pis answer but don't accept this computer's SSH key: $key"
  echo "  - The Pis only take keys that were on your GitHub account, or in"
  echo "    secrets/authorized_keys, at the last make apply. Add this computer's public key"
  echo "    (~/.ssh/id_ed25519.pub) at https://github.com/settings/keys, then run make apply on a"
  echo "    computer that works."
  echo "  More: docs/changing-settings.md#a-second-computer"
  echo "  To see which keys SSH offers: ssh -v $user@${key%% *}"
fi
if [[ -n $hostkey ]]; then
  shown=1
  echo
  echo "SSH has a different host key on record for: $hostkey"
  echo "  Expected after re-flashing a Pi. Otherwise, find out why before going on. To forget the old key:"
  for h in $hostkey; do echo "    ssh-keygen -R $h"; done
fi
if [[ -n $down ]]; then
  shown=1
  echo
  echo "These Pis' names resolve but nothing answers on SSH: $down"
  echo "  (Ansible tries the LAN first, then the tailnet.)"
  echo "  Is the Pi powered and on the network (or on the tailnet, if you're away)?"
  echo "  Check from here: ssh $user@${down%% *}.home.arpa   (away: ssh $user@${down%% *})"
fi
if [[ $shown -eq 0 ]]; then
  echo
  echo "A Pi above didn't answer. Try it by hand to see why: ssh $user@<hostname>"
fi
echo
echo "A Pi you haven't set up yet? Remove it from ansible/inventory/hosts.yml"
echo "(make new-pi adds it back later). To check just one Pi: make ping LIMIT=octopi"
