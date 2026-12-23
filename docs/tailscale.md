# Tailscale on every Pi

Every Pi gets [Tailscale](https://tailscale.com) from the **tailscale** role, which
`make apply` runs on all Pis straight after the base role. You can then reach the Pis
from anywhere you're logged in to your tailnet, e.g. `ssh admin@octopi` from your
laptop on another network. OctoEverywhere keeps working as before; the two don't
interfere.

## What the role does

- Adds Tailscale's own apt repository. Its signing key is checked against a pinned
  SHA-256 before apt trusts it (`tailscale_apt_key_checksum`); if Tailscale ever
  changes the key, `make apply` stops instead of trusting a new one.
- Installs `tailscale`, enables `tailscaled`, and lets unattended-upgrades install
  new Tailscale releases daily, like Debian's security updates
  (`tailscale_auto_update: false` to update it yourself).
- **Firewall:** everything arriving over the tailnet (interface `tailscale0`) is let
  in, and UDP 41641 is open so peers can connect directly instead of through a relay.
  SSH from the LAN works exactly as before. Who on the tailnet can reach a Pi is
  decided by your tailnet's access rules in the admin console.
- **Joins the tailnet** with a login link (below). A Pi that is already logged in is
  left alone, so re-running `make apply` never re-joins it. If you don't open the link
  in time, `make apply` prints a warning; it doesn't fail.
- `make health` shows each Pi's Tailscale state and warns when one is not in the
  tailnet.

## Joining: the login link

The first `make apply` on a Pi prints a link for it, and waits up to 5 minutes:

```
ACTION NEEDED: add octopi to your tailnet by opening this link
  https://login.tailscale.com/a/1a2b3c4d5e6f
Waiting up to 300 seconds for you to approve it...
```

1. Open the link, log in to Tailscale if asked, and click **Connect**. `make apply`
   notices within a few seconds and carries on. With both Pis in one run, you get one
   link each.
2. In the [admin console](https://login.tailscale.com/admin/machines), under
   **Machines**, the Pi shows up with its inventory name. Click **...** >
   **Disable key expiry** on it, or it drops off the tailnet when its key expires
   (180 days by default) and needs logging in again.

Missed it? The link keeps working after `make apply` moves on, so you can still open
it; or run `make apply` again for a fresh one. `tailscale_login_wait: 0` prints the
link without waiting.

Nothing is stored in the repo or on your computer. A rebuilt Pi just asks again.

For runs nobody watches, an auth key joins without the link:
`TAILSCALE_AUTHKEY=tskey-auth-... make apply` (keys are under **Settings > Keys** in
the admin console). It is used only while a Pi is logged out, written to a root-only
file in `/run` on the Pi for the `tailscale up` call, so it never appears in the
process list, and deleted right after. Never commit a key.

## Settings

Put these in `ansible/inventory/group_vars/pis.yml`, or `host_vars/<pi>.yml` for one Pi:

| Variable | Default | |
| --- | --- | --- |
| `tailscale_ssh` | `false` | [Tailscale SSH](#tailscale-ssh): logins over the tailnet checked by your access rules instead of SSH keys. Plain SSH with your key works over the tailnet without it |
| `tailscale_firewall_trust_tailnet` | `true` | `false`: let in only SSH from the tailnet, not every port |
| `tailscale_login_wait` | `300` | Seconds `make apply` waits for you to open a Pi's login link. `0`: print it and carry on |
| `tailscale_hostname` | inventory name | The Pi's name in the tailnet and in MagicDNS |
| `tailscale_up_args` | `[]` | Extra flags for the first `tailscale up`, e.g. `["--advertise-tags=tag:pi"]` |
| `tailscale_auto_update` | `true` | New Tailscale releases through unattended-upgrades |

`tailscale_ssh` is applied on every run, also to Pis that joined earlier. The other
`tailscale up` settings only apply when a Pi joins; change them on a joined Pi with
`sudo tailscale set ...`.

## Testing

CI runs the role's Molecule test (`make molecule ROLE=tailscale` locally) in the arm64
Debian container: it installs Tailscale from the real repository, checks the key is
Tailscale's (fingerprint `2596A99EAAB33821893C0A79458CA832957F5868`), that
unattended-upgrades picks up Tailscale's origin, that `tailscaled` runs, that the
firewall lets in `tailscale0` and UDP 41641 while LAN SSH stays. It also asks
Tailscale's servers for a real login link and checks the Pi is waiting on it, with the
wait turned off so nothing hangs: the run warns instead of failing, and a second run
changes nothing. Opening the link needs your tailnet, so that part is in the smoke test.

## LAN first

`make ping`, `make apply` and the other targets reach each Pi over the LAN when they
can, and over the tailnet when they can't, so it doesn't matter whether Tailscale is
running on your computer:

1. The Pi's LAN name (`ansible_host` in `ansible/inventory/hosts.yml`, e.g.
   `octopi.home.arpa`) gets 3 seconds to answer on port 22.
2. If it doesn't resolve or doesn't answer (you're away from home), the Pi's Tailscale
   name (`tailscale_hostname`, the inventory name: `octopi`) is used through MagicDNS.

`scripts/ssh-lan-first.py` does this as SSH's `ProxyCommand`, set for every Pi in
`group_vars/pis.yml`, with only Python's standard library, so it works the same on
Linux, macOS and WSL. Ansible keeps each SSH connection open for a minute, so the
choice is made about once per Pi per run. `PI_LAN_TIMEOUT=10 make apply` gives a slow
LAN longer.

Both ways reach the same OpenSSH with the same host key, and SSH files it under the
inventory name (`HostKeyAlias`), so switching between home and away never asks about
host keys. After re-flashing a Pi: `ssh-keygen -R octopi` (`make new-pi` does it for
you).

For plain `ssh` by hand, the same in `~/.ssh/config` (adjust the path to your clone):

```
Host pilab-living pilab-rack octopi
  User admin
  ProxyCommand python3 ~/pi-setup/scripts/ssh-lan-first.py %n.home.arpa %p %n
```

Then `ssh octopi` goes over the LAN at home and the tailnet away, and shares
known_hosts entries with Ansible.

## Tailscale SSH

Off in this repo (`tailscale_ssh: false` in `group_vars/pis.yml`). With it off, SSH
over the tailnet is ordinary OpenSSH with your key, exactly like over the LAN, so
`make apply` behaves the same wherever you are and the tailnet policy can't lock
Ansible out. Each computer that runs `make apply` needs its key on
your GitHub account or in `secrets/authorized_keys` ([a second computer](changing-settings.md#a-second-computer)).

[Tailscale SSH](https://tailscale.com/kb/1193/tailscale-ssh) (`tailscale_ssh: true`)
makes `tailscaled` answer SSH on the tailnet itself, letting logins in by your
Tailscale account and the tailnet policy instead of keys. It was on here until it
turned out to fight the LAN-first connection: at home Ansible goes over the LAN, where
only keys work, so a computer without a key gains nothing; away from home, any policy
without an `accept` rule for you (no rule: *tailnet policy does not permit you to SSH
to this node*; the default `check` rule: a browser re-confirmation every 12 hours,
which Ansible can't do) stops `make apply`.

If you turn it back on, first add an `accept` rule under `ssh` in
[Access controls](https://login.tailscale.com/admin/acls):

```json
"ssh": [
  {
    "action": "accept",
    "src":    ["autogroup:member"],
    "dst":    ["autogroup:self"],
    "users":  ["autogroup:nonroot", "root"]
  }
]
```

`autogroup:self` covers Pis logged in with your own account, which is what the login
link does; a Pi joined with a tagged auth key needs a rule naming that tag in `dst`.
Switching either way is one `make apply`. If Ansible is connected over the tailnet at
the time, switching cuts its session: the role switches in the background, reconnects
and carries on, and stops with a message pointing here if it can't log in again.

## Smoke test on the real Pis

- [ ] `make apply` prints a login link for each Pi; opening it and clicking
      **Connect** lets the run carry on within a few seconds, with no warning about
      the tailnet
- [ ] Each Pi shows up under **Machines** in the admin console with its inventory
      name (`octopi`, `pilab-living`, `pilab-rack`), and you've disabled key expiry on it
- [ ] `make apply` again: `changed=0`, and no login link is printed
- [ ] `ssh admin@pilab-living.home.arpa` and `ssh admin@pilab-rack.home.arpa` still work from the LAN, without Tailscale on your computer
- [ ] From a computer on the tailnet but not on your LAN (e.g. a laptop on a phone
      hotspot): `ssh admin@octopi` logs in
- [ ] From that computer, <http://octopi> loads OctoPrint
- [ ] `tailscale ping octopi` from that computer eventually says `via <ip>:41641`
      (a direct connection, not `via DERP`)
- [ ] OctoEverywhere still shows the printer online on octoeverywhere.com
- [ ] `make health` shows `Tailscale: Running` for each Pi
- [ ] At home with Tailscale running on your computer: `make apply LIMIT=pilab-living`
      works, and `ss -tn dst :22` (macOS:
      `netstat -an | grep '\.22 '`) during the run shows the Pi's LAN address, not
      100.x
- [ ] Away from home (phone hotspot), signed in to the tailnet: `make ping` answers
      `pong` for every Pi, with no host key question
- [ ] Back home: `make ping` again, still no host key question
- [ ] `tailscale debug prefs | grep RunSSH` on each Pi says `false` after `make apply`
- [ ] `ssh admin@octopi` over the tailnet from a computer whose key is NOT on
      your GitHub account or in `secrets/authorized_keys` is refused (`Permission denied (publickey)`)
