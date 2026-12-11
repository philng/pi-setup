#!/usr/bin/env bash
# Tests for scripts/ssh-lan-first.py, the ProxyCommand that reaches a Pi over the
# LAN first and over the tailnet if the LAN doesn't answer. Fake SSH servers on
# 127.0.0.1 (and 127.0.0.2 where the OS allows it; not macOS) stand in for the
# Pi, each with its address as its banner. Real OpenSSH connects through the
# script, and its -v output says whose banner it got.
# With Ansible on PATH, the ProxyCommand comes from group_vars/pis.yml as Ansible
# renders it, so the quoting is tested too. Works on Linux and macOS (bash 3.2).
set -euo pipefail

SRC=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
PY=$(command -v python3)
tmp=$(mktemp -d)
pids=()
cleanup() { for p in ${pids[@]+"${pids[@]}"}; do kill "$p" 2>/dev/null || true; done; rm -rf "$tmp"; }
trap cleanup EXIT

# A fake SSH server: sends its banner to each client, then hangs up.
cat > "$tmp/banner.py" <<'PY'
import socket, sys
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind((sys.argv[1], int(sys.argv[2])))
s.listen(8)
open(sys.argv[4], "w").close()  # ready
while True:
    c, _ = s.accept()
    c.sendall(b"SSH-2.0-" + sys.argv[3].encode() + b"\r\n")
    c.close()
PY

port=$("$PY" -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
"$PY" "$tmp/banner.py" 127.0.0.1 "$port" one "$tmp/one.ready" & pids+=($!)
two=0
if "$PY" -c 'import socket; socket.socket().bind(("127.0.0.2", 0))' 2>/dev/null; then
  two=1
  "$PY" "$tmp/banner.py" 127.0.0.2 "$port" two "$tmp/two.ready" & pids+=($!)
fi
for _ in $(seq 50); do [[ -f $tmp/one.ready && ( $two -eq 0 || -f $tmp/two.ready ) ]] && break; sleep 0.1; done
closed=$("$PY" -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')

PROXY="$PY $SRC/scripts/ssh-lan-first.py %h %p"
fails=0
# reach NAME LAN TAILNET EXPECTED [PORT]: ssh to LAN through the script, whose
# fallback is TAILNET; EXPECTED is the banner it should get, or an error text.
reach() {
  local name=$1 lan=$2 tailnet=$3 want=$4 p=${5:-$port} got
  got=$(PI_LAN_TIMEOUT=1 ssh -v -F /dev/null -o BatchMode=yes -o ConnectTimeout=20 \
    -o ProxyCommand="$PROXY $tailnet" -p "$p" "test@$lan" true 2>&1 || true)
  case $want in
    one | two) want="remote software version $want" ;;
  esac
  if [[ $got != *"$want"* ]]; then
    echo "FAIL $name: no '$want' in:"; echo "$got" | tail -15; fails=$((fails + 1)); return
  fi
  echo "ok   $name"
}

reach "LAN answers: goes over the LAN" 127.0.0.1 pi.invalid one
reach "LAN name unknown (away): tailnet" pi.home.invalid 127.0.0.1 one
reach "LAN address silent: tailnet" 192.0.2.1 127.0.0.1 one
reach "same address twice: works" 127.0.0.1 127.0.0.1 one
if [[ $two -eq 1 ]]; then
  reach "both answer: LAN wins" 127.0.0.1 127.0.0.2 one
  reach "both answer: LAN wins (swapped)" 127.0.0.2 127.0.0.1 two
else
  echo "skip both-answer cases (no 127.0.0.2 here)"
fi
reach "neither resolves: ssh's own wording" pi.home.invalid pi.invalid \
  "ssh: Could not resolve hostname pi.home.invalid or pi.invalid"
reach "tailnet refuses: ssh's own wording" pi.home.invalid 127.0.0.1 \
  "ssh: connect to host 127.0.0.1 port $closed: Connection refused" "$closed"

# make ping's hints still understand the script's errors.
hint=$(printf '%s\n' 'octopi | UNREACHABLE! => {"msg": "Failed to connect to the host via ssh: ssh: Could not resolve hostname octopi.home.arpa or octopi: Name or service not known\r\nConnection closed by UNKNOWN port 65535"}' \
  | "$SRC/scripts/ssh-hints.sh")
if [[ $hint == *"by name: octopi"* ]]; then echo "ok   make ping hint for unresolved names"
else echo "FAIL make ping hint for unresolved names:"; echo "$hint"; fails=$((fails + 1)); fi

# A relayed session carries data both ways (a real SSH session, not just a banner).
echo_py="$tmp/echo.py"
cat > "$echo_py" <<'PY'
import socket, sys
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0)); s.listen(1); print(s.getsockname()[1], flush=True)
c, _ = s.accept()
while True:
    d = c.recv(65536)
    if not d: break
    c.sendall(d)
c.close()
PY
"$PY" "$echo_py" > "$tmp/echo.port" & pids+=($!)
for _ in $(seq 50); do [[ -s $tmp/echo.port ]] && break; sleep 0.1; done
data=$(head -c 300000 /dev/zero | tr '\0' 'x')
got=$(printf '%s' "$data" | "$PY" "$SRC/scripts/ssh-lan-first.py" pi.home.invalid "$(cat "$tmp/echo.port")" 127.0.0.1)
if [[ ${#got} -eq ${#data} ]]; then echo "ok   relays 300 kB both ways"
else echo "FAIL relay: sent ${#data} bytes, got ${#got}"; fails=$((fails + 1)); fi

# The ProxyCommand exactly as Ansible renders it from group_vars/pis.yml.
if command -v ansible >/dev/null; then
  args=$(cd "$SRC/ansible" && ANSIBLE_CONFIG=$PWD/ansible.cfg ansible octopi -c local -o \
    -m ansible.builtin.debug -a 'msg={{ ansible_ssh_common_args }}' \
    -e ansible_host=pi.home.invalid -e pi_tailnet_name=127.0.0.1 2>/dev/null \
    | sed -n 's/.*"msg": "\(.*\)"}.*/\1/p')
  got=$(ARGS=$args "$PY" -c 'import os, shlex, sys; sys.stdout.write("\0".join(shlex.split(os.environ["ARGS"])))' \
    | xargs -0 sh -c 'PI_LAN_TIMEOUT=1 ssh -v -F /dev/null -o BatchMode=yes "$@" -p '"$port"' test@pi.home.invalid true 2>&1' sh 2>/dev/null || true)
  if [[ $args == *"HostKeyAlias=octopi"* && $got == *"remote software version one"* ]]; then
    echo "ok   Ansible's rendered ProxyCommand falls back to the tailnet"
  else
    echo "FAIL Ansible's ProxyCommand: args '$args'"; echo "$got" | tail -15; fails=$((fails + 1))
  fi
else
  echo "skip Ansible's rendered ProxyCommand (no ansible on PATH)"
fi

[[ $fails -eq 0 ]] || { echo "$fails failed"; exit 1; }
