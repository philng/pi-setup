#!/usr/bin/env bash
# Exercise client/windows/usbip-stream.ps1 with PowerShell 7 (preinstalled on
# GitHub's Ubuntu runners) against a fake usbip.exe.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
PS1="$ROOT/client/windows/usbip-stream.ps1"
if ! command -v pwsh >/dev/null; then
  [[ -z ${CI:-} ]] || { echo "pwsh is missing on the CI runner"; exit 1; }
  echo "pwsh not installed; skipping Windows client tests"; exit 0
fi
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

# The Pi exports the Steam puck, the Flydigi dongle and a keyboard nobody asked
# for. The first `list` fails (Pi not up yet) and the first attach of the
# Flydigi fails, so attach has to retry both. GONE lists bus ids that have
# dropped off the export list (attached elsewhere, unplugged).
cat > "$T/usbip" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >> "$CALLS"
case "$1" in
  list)
    [[ -e $STATE/listed || -n ${ALWAYS_DOWN:-} ]] || { touch "$STATE/listed"; echo "connect failed" >&2; exit 1; }
    [[ -z ${ALWAYS_DOWN:-} && ! -e $STATE/down ]] || exit 1
    echo "Exportable USB devices"
    echo "======================"
    echo " - pilab-living"
    while read -r busid desc; do
      [[ " ${GONE:-} " == *" $busid "* ]] && continue
      echo "      $busid: $desc"
      echo "           : /sys/devices/platform/scb/fd500000.pcie/pci0000:00/0000:00:00.0/0000:01:00.0/usb1/1-1/$busid"
      echo "           : (Defined at Interface level) (00/00/00)"
      echo
    done <<'OUT'
1-1.3 Valve Software : unknown product (28de:1304)
1-1.2.1.4 unknown vendor : unknown product (37D7:6001)
1-1.4 Riitek : Wireless Keyboard (1997:2433)
OUT
    ;;
  attach)
    [[ $2 == --stop-all ]] && exit 0
    if [[ "$*" == *1-1.2.1.4* && ! -e $STATE/retried ]]; then touch "$STATE/retried"; echo "busy" >&2; exit 1; fi
    exit 0 ;;
  detach) exit 0 ;;
esac
FAKE
chmod +x "$T/usbip"
export USBIP_EXE="$T/usbip" CALLS="$T/calls" STATE="$T" USBIP_STREAM_LOG="$T/log/stream.log"
ACTIVE="$T/log/usbip-stream.active"
run() { pwsh -NoProfile -NonInteractive -File "$PS1" "$@"; }

# attach: only the default IDs (Steam puck, Flydigi), by ID, retrying both failures.
out=$(run attach -Server pilab-living)
echo "$out"
grep -q 'pilab-living is not answering yet' <<<"$out"
grep -q 'attached pilab-living:1-1.3 (28de:1304)' <<<"$out"
grep -q 'could not attach pilab-living:1-1.2.1.4' <<<"$out"
grep -q 'attached pilab-living:1-1.2.1.4 (37d7:6001)' <<<"$out"
[[ $(grep -c '^attach -r pilab-living -b 1-1.2.1.4$' "$T/calls") == 2 ]]
if grep -q -- '-b 1-1.4$' "$T/calls"; then echo "attached a device that wasn't asked for"; exit 1; fi
if grep -q 'not attached' <<<"$out"; then echo "complained about a device it attached"; exit 1; fi
grep -q 'attached pilab-living:1-1.3' "$T/log/stream.log"
[[ -e $ACTIVE ]] || { echo "attach did not mark the stream as running"; exit 1; }

# Other IDs (comma list in one argument, as powershell.exe -File passes it), and "all".
: > "$T/calls"
run attach -Devices '1997:2433,dead:beef' > "$T/out"
grep -qx 'attach -r pilab-living -b 1-1.4' "$T/calls"
[[ $(grep -c '^attach -r' "$T/calls") == 1 ]]
grep -q 'not attached: dead:beef' "$T/out"
: > "$T/calls"
USBIP_DEVICES=all run attach > /dev/null
[[ $(grep -c '^attach -r' "$T/calls") == 3 ]]

# A wanted dongle that isn't exported (held by the Linux PC) is reported, not retried forever.
: > "$T/calls"
out=$(GONE=1-1.2.1.4 run attach)
grep -q 'not attached: 37d7:6001' <<<"$out"

# A Pi that never answers must not block the stream: give up, exit 0.
: > "$T/calls"
out=$(ALWAYS_DOWN=1 run attach -TimeoutSeconds 1)
grep -q 'gave up after 1 s' <<<"$out"
if grep -q '^attach' "$T/calls"; then echo "attached without a server"; exit 1; fi

# detach: hands everything back and clears the running mark.
: > "$T/calls"
run detach
grep -qx 'attach --stop-all' "$T/calls"
grep -qx 'detach --all' "$T/calls"
[[ ! -e $ACTIVE ]] || { echo "detach left the stream marked as running"; exit 1; }

# watch between streams: leaves the dongles alone.
: > "$T/calls"
run watch -Rounds 2 -IntervalSeconds 0 > /dev/null
if grep -q '^attach' "$T/calls"; then echo "watch attached with no stream running"; exit 1; fi

# watch during a stream: the Steam puck dropped (it's exportable again), the
# Flydigi is still attached here (not exported). Re-attach only the puck.
touch "$ACTIVE"
: > "$T/calls"
GONE=1-1.2.1.4 run watch -Rounds 1 -IntervalSeconds 0 > /dev/null
grep -qx 'attach -r pilab-living -b 1-1.3' "$T/calls"
[[ $(grep -c '^attach -r' "$T/calls") == 1 ]]

# watch with the Pi gone: says so once, not every pass.
touch "$T/down"
out=$(run watch -Rounds 3 -IntervalSeconds 0)
[[ $(grep -c 'is not answering' <<<"$out") == 1 ]]
rm "$T/down"

# watch -AtStartup: a stream left marked by a reboot is forgotten.
: > "$T/calls"
run watch -AtStartup -Rounds 1 -IntervalSeconds 0 > /dev/null
[[ ! -e $ACTIVE ]] || { echo "-AtStartup kept a stale stream mark"; exit 1; }
if grep -q '^attach' "$T/calls"; then echo "watch -AtStartup attached"; exit 1; fi

# No usbip-win2 installed: log it, still exit 0.
out=$(USBIP_EXE="$T/missing.exe" run attach)
grep -q 'usbip.exe not found' <<<"$out"

if pwsh -NoProfile -NonInteractive -File "$PS1" bogus 2>/dev/null; then echo "bad action should fail"; exit 1; fi
echo "windows client tests passed"
