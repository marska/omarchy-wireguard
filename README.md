# omarchy-wireguard

WireGuard status and on/off toggle for the [Omarchy](https://omarchy.org/) bar.

![WireGuard popup in the Omarchy bar](preview.png)

A bar widget for the WireGuard tunnels managed by NetworkManager. The icon is lit
when any tunnel is up, red when none is or one is not responding, and dimmed while one is connecting or disconnecting.
Clicking it opens a popup in the style of the built-in network panel:

- a list of all tunnels, when there is more than one; click a row to see its
  details,
- an on/off switch per tunnel (`nmcli connection up/down`, runs as your user, no root privileges),
- ping and packet loss through the tunnel,
- a minimal line chart of the last 2 minutes of pings, with jitter and the worst
  ping; lost probes break the line with a red bar,
- live receive/send rate, total downloaded/uploaded, tunnel IP, connection time,
- peer endpoint, allowed IPs and public key (click to copy), hidden while every
  tunnel is down,
- tunnel DNS server and lookup time through the tunnel.

State follows `nmcli monitor`, so changes made elsewhere show up immediately.
The selected tunnel is pinged every 10 s in the background (every 2 s with the popup
open), so a dead link turns the icon red within about 30 s. DNS probes only run
while the popup is open.

### No response

NetworkManager reports a tunnel as connected even if the server never answers.
The plugin shows "NO RESPONSE" instead when a tunnel sends data and

- nothing has ever come back for 15 s (wrong key, unreachable or blocked server),
- nothing has come back for 4 minutes on a tunnel that used to work, or
- the selected tunnel loses 3 pings in a row.

### Several tunnels at once

Tunnels to specific networks run side by side. Two tunnels that both route all
traffic (`0.0.0.0/0` or `::/0`) would fight over the default route, so turning
one on turns the other off.

## Requirements

- Omarchy with the Quickshell-based `omarchy-shell`
- At least one WireGuard connection in NetworkManager (`nmcli connection import type wireguard file wg0.conf`)
- `ping`, `resolvectl` (systemd-resolved), `wl-copy`

## Install

```bash
omarchy plugin add https://github.com/marska/omarchy-wireguard.git --enable
```

Move it next to the network icon if you like:

```bash
omarchy bar move marska.wireguard --before omarchy.network
```

## Remove

```bash
omarchy plugin remove marska.wireguard
```

This deletes the plugin from `~/.config/omarchy/plugins/` and drops its bar entry.
The WireGuard connections themselves stay in NetworkManager untouched.

## Usage

| Action | Result |
|---|---|
| Left click | Open/close the popup |
| Right click | Toggle the selected tunnel without opening the popup |
| Middle click | Refresh |
| Up / Down in the popup | Select a tunnel |
| `w` / Enter in the popup | Toggle the selected tunnel |
| `r` in the popup | Refresh |

From a terminal or keybinding:

```bash
omarchy-shell marska.wireguard toggleTunnel                # the selected tunnel
omarchy-shell marska.wireguard toggleConnection work-vpn   # a tunnel by name
omarchy-shell marska.wireguard status
omarchy-shell marska.wireguard open
```

## Settings

Set them on the widget entry in `~/.config/omarchy/shell.json`:

| Key | Default | Meaning |
|---|---|---|
| `connection` | `""` | NetworkManager connection selected by default; empty picks the first one that is up |
| `pingHost` | `""` | Host pinged through the tunnel, or `name=host` pairs separated by commas; empty uses the tunnel's DNS server |
| `dnsTestHost` | `"example.com"` | Name resolved through the tunnel to time DNS lookups; for a tunnel whose DNS only serves certain domains, use a name in one of them |
| `refreshIntervalSec` | `60` | Fallback refresh interval while the popup is closed |

```json
{ "id": "marska.wireguard", "connection": "work-vpn", "pingHost": "10.0.0.1" }
```

## Limitations

- Only the selected tunnel is pinged.
- A tunnel without a DNS server is not pinged unless `pingHost` names a host for it.
- Only the first peer of a multi-peer connection is shown.
- Last handshake time is not shown: reading it (`wg show`) requires root.

## License

MIT
