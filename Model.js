.pragma library

// Prints every WireGuard profile as KEY:VALUE lines (nmcli -t format), each
// profile starting at its connection.id line, then one DEV line with traffic
// counters per active device. An inactive profile prints no GENERAL.* lines,
// which reads as "down". Exit 3 means there are no profiles.
var statusScript = `
args=()
while IFS=: read -r type uuid; do
  [ "$type" = wireguard ] && args+=(uuid "$uuid")
done < <(nmcli -t -f TYPE,UUID connection show)
[ "\${#args[@]}" -gt 0 ] || exit 3
out=$(nmcli -t -f connection.id,connection.uuid,ipv4.never-default,GENERAL.STATE,GENERAL.DEVICES,IP4.ADDRESS,IP4.DNS,wireguard.peers connection show "\${args[@]}")
[ -n "$out" ] || exit 3
printf '%s\\n' "$out"
printf '%s\\n' "$out" | sed -n 's/^GENERAL.DEVICES://p' | while read -r dev; do
  sys=/sys/class/net/$dev
  [ -n "$dev" ] && [ -d "$sys" ] || continue
  printf 'DEV:%s:%s:%s:%s\\n' "$(cat "$sys/statistics/rx_bytes")" "$(cat "$sys/statistics/tx_bytes")" "$(stat -c %Z "$sys")" "$dev"
done
`

// $1 is up or down, $2 the profile's UUID; the rest are UUIDs of tunnels to
// take down first.
var toggleScript = `
action=$1 target=$2
shift 2
for other in "$@"; do nmcli connection down uuid "$other" || exit; done
exec nmcli connection "$action" uuid "$target"
`

function emptyTunnel() {
  return { name: "", uuid: "", state: "", device: "", address: "", dns: "", neverDefault: false, peerKey: "", endpoint: "", allowedIps: "", rx: -1, tx: -1, since: 0, silent: false }
}

// All tunnels, sorted by name so rows keep their place when one connects.
function parseStatus(text) {
  var tunnels = []
  var current = null
  var lines = String(text || "").split("\n")
  for (var i = 0; i < lines.length; i++) {
    var line = lines[i]
    var sep = line.indexOf(":")
    if (sep < 0) continue
    var key = line.slice(0, sep)
    var value = line.slice(sep + 1)
    if (key === "connection.id") {
      current = emptyTunnel()
      current.name = value
      tunnels.push(current)
    } else if (key === "DEV") applyCounters(value, tunnels)
    else if (current === null) continue
    else if (key === "connection.uuid") current.uuid = value
    else if (key === "ipv4.never-default") current.neverDefault = value === "yes"
    else if (key === "GENERAL.STATE") current.state = value
    else if (key === "GENERAL.DEVICES") current.device = value
    else if (key.indexOf("IP4.ADDRESS") === 0 && current.address === "") current.address = value
    else if (key.indexOf("IP4.DNS") === 0 && current.dns === "") current.dns = value
    else if (key === "wireguard.peers") parsePeer(value, current)
  }
  return tunnels.sort(function(a, b) { return a.name < b.name ? -1 : (a.name > b.name ? 1 : 0) })
}

// "rx:tx:since:device"
function applyCounters(value, tunnels) {
  var parts = value.split(":")
  var device = parts.slice(3).join(":")
  for (var i = 0; i < tunnels.length; i++) {
    if (tunnels[i].device !== device) continue
    tunnels[i].rx = Number(parts[0])
    tunnels[i].tx = Number(parts[1])
    tunnels[i].since = Number(parts[2])
  }
}

// "<public key> allowed-ips=a;b endpoint=host:port", peers separated by ",".
// Only the first peer of a multi-peer profile is shown.
function parsePeer(value, result) {
  var parts = String(value).split(",")[0].trim().split(/\s+/)
  result.peerKey = parts[0] || ""
  for (var i = 1; i < parts.length; i++) {
    var part = parts[i]
    if (part.indexOf("allowed-ips=") === 0) result.allowedIps = part.slice(12).split(";").filter(Boolean).join(", ")
    else if (part.indexOf("endpoint=") === 0) result.endpoint = part.slice(9)
  }
}

// The tunnel the details describe: the one picked by the user, else the
// configured one, else the first that is up, else the first.
function pick(tunnels, uuid, preferredName) {
  function first(test) {
    for (var i = 0; i < tunnels.length; i++) if (test(tunnels[i])) return tunnels[i]
    return null
  }
  return first(function(t) { return uuid !== "" && t.uuid === uuid })
    || first(function(t) { return preferredName !== "" && t.name === preferredName })
    || first(function(t) { return t.state === "activated" })
    || tunnels[0] || emptyTunnel()
}

// NM calls a tunnel activated as soon as its interface exists, whether or not
// the server ever answers. Marks tunnels that keep sending and get nothing back:
// 15 s for one that never got an answer, else 4 min, since a live WireGuard
// session in use renews its handshake (an answer) at least every 3 min.
// Returns the bookkeeping to pass in as `history` next time; t is in seconds.
function markSilent(history, tunnels, t) {
  var next = {}
  tunnels.forEach(function(tunnel) {
    if (tunnel.state !== "activated" || tunnel.rx < 0) return
    var before = history[tunnel.uuid]
    // A changed rx is an answer; a lower tx is a new interface after a reconnect.
    if (!before || before.rx !== tunnel.rx || tunnel.tx < before.tx)
      before = { tx: tunnel.rx === 0 ? 0 : tunnel.tx, waitingSince: 0 }
    var waitingSince = before.waitingSince || (tunnel.tx > before.tx ? t : 0)
    tunnel.silent = waitingSince > 0 && t - waitingSince >= (tunnel.rx === 0 ? 15 : 240)
    next[tunnel.uuid] = { rx: tunnel.rx, tx: tunnel.tx, waitingSince: waitingSince }
  })
  return next
}

function takesAllTraffic(tunnel) {
  return !tunnel.neverDefault && /(^|, )(0\.0\.0\.0|::)\/0(,|$)/.test(tunnel.allowedIps)
}

// Two tunnels that both route all traffic fight over the default route, so
// starting one stops the other. Tunnels to specific networks run side by side.
function conflicting(tunnels, target) {
  if (!takesAllTraffic(target)) return []
  return tunnels.filter(function(t) {
    return t.uuid !== target.uuid && (t.state === "activated" || t.state === "activating") && takesAllTraffic(t)
  }).map(function(t) { return t.uuid })
}

// The pingHost setting is one host for every tunnel, or "name=host, name=host".
function pingHostFor(setting, tunnel) {
  var text = String(setting || "").trim()
  if (text !== "" && text.indexOf("=") < 0) return text
  var entries = text.split(",")
  for (var i = 0; i < entries.length; i++) {
    var sep = entries[i].lastIndexOf("=")
    if (sep > 0 && entries[i].slice(0, sep).trim() === tunnel.name) return entries[i].slice(sep + 1).trim()
  }
  return tunnel.dns
}

function parsePing(text) {
  var match = /time[=<]([0-9.]+)/.exec(String(text || ""))
  return match ? parseFloat(match[1]) : -1
}

// Mean change between consecutive answered probes (RFC 3550 style, unsmoothed);
// -1 until there are two in a row.
function jitter(samples) {
  var sum = 0
  var count = 0
  for (var i = 1; i < samples.length; i++) {
    if (samples[i] < 0 || samples[i - 1] < 0) continue
    sum += Math.abs(samples[i] - samples[i - 1])
    count++
  }
  return count > 0 ? sum / count : -1
}

function parseDnsLookup(text) {
  var match = /in ([0-9.]+)\s*ms/.exec(String(text || ""))
  return match ? parseFloat(match[1]) : -1
}

function formatBytes(bytes) {
  var n = Number(bytes)
  if (!isFinite(n) || n < 0) n = 0
  if (n < 1024) return Math.round(n) + " B"
  if (n < 1024 * 1024) return (n / 1024).toFixed(1) + " KB"
  if (n < 1024 * 1024 * 1024) return (n / (1024 * 1024)).toFixed(1) + " MB"
  return (n / (1024 * 1024 * 1024)).toFixed(2) + " GB"
}

function formatRate(bytesPerSec) {
  return formatBytes(bytesPerSec) + "/s"
}

function formatMs(ms) {
  var value = parseFloat(ms)
  if (!isFinite(value) || value < 0) return "Timeout"
  return value.toFixed(value > 0 && value < 10 ? 1 : 0) + " ms"
}

function formatDuration(seconds) {
  var s = Math.max(0, Math.floor(seconds))
  var d = Math.floor(s / 86400)
  var h = Math.floor((s % 86400) / 3600)
  var m = Math.floor((s % 3600) / 60)
  if (d > 0) return d + " d " + h + " h"
  if (h > 0) return h + " h " + m + " min"
  if (m > 0) return m + " min"
  return s + " s"
}

function shortKey(key) {
  var k = String(key || "")
  return k.length > 16 ? k.slice(0, 8) + "…" + k.slice(-6) : k
}
