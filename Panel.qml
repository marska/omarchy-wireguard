import QtQuick
import QtQuick.Layouts
import QtQuick.Shapes
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Ui
import "Model.js" as Model

// WireGuard tunnels from NetworkManager: a bar button (lit when any is up, red
// when none is, dimmed while switching) with a popup in the style of the network
// panel — on/off switches, then link stats, peer and DNS of the selected tunnel.
// Left click opens the popup, right click toggles the selected tunnel, middle
// click refreshes. State follows `nmcli monitor` events; the timer is only a
// fallback. The selected tunnel is pinged every 10 s (2 s with the popup open) to
// catch a dead link; DNS probes run only while it is open.
Panel {
  id: root
  moduleName: "marska.wireguard"
  ipcTarget: "marska.wireguard"
  // Owns the single IpcHandler the target permits, to add toggleTunnel/status.
  manageIpc: false

  readonly property string preferredConnection: setting("connection", "")
  readonly property int refreshIntervalSec: setting("refreshIntervalSec", 60)
  readonly property string pingHostSetting: setting("pingHost", "")
  readonly property string dnsTestHost: setting("dnsTestHost", "example.com")

  property var tunnels: []
  property string selectedUuid: ""       // picked by the user; empty until then
  property var info: Model.emptyTunnel() // the selected tunnel
  property int hoverIndex: -1
  property var silenceHistory: ({})      // see Model.markSilent
  property bool missing: false
  property string lastError: ""

  readonly property bool connected: info.state === "activated"
  readonly property bool anyConnected: tunnels.some(function(t) { return t.state === "activated" })
  readonly property bool busy: toggleProc.running || tunnels.some(function(t) { return isTransitioning(t) })
  readonly property bool anyNoResponse: tunnels.some(function(t) { return noResponse(t) })
  // Connected but not heard from yet: look again soon instead of in a minute.
  readonly property bool awaitingAnswer: tunnels.some(function(t) { return t.state === "activated" && t.rx === 0 && !t.silent })
  readonly property bool multiple: tunnels.length > 1
  readonly property string pingHost: Model.pingHostFor(pingHostSetting, info)

  // Throughput from deltas between successive samples; a new device resets
  // the baseline so a reconnect doesn't manufacture a spike.
  property real prevRx: -1
  property real prevTx: -1
  property real prevSampleTime: 0
  property string prevDevice: ""
  property real downloadRate: 0
  property real uploadRate: 0

  property var pingSamples: []           // ms, -1 for a lost probe; newest last
  property real lastPingAt: 0
  property int failedPings: 0            // consecutive, popup open or not
  // Up as far as NetworkManager knows, but nothing answers through it.
  readonly property bool unreachable: connected && failedPings >= 3
  readonly property int pingWindow: 20   // samples behind the ping and loss figures
  readonly property int pingHistory: 60  // samples in the chart: 2 min at one probe per 2 s
  readonly property var recentPings: pingSamples.slice(-pingWindow)
  readonly property real pingLatency: {
    var recent = recentPings.slice(-5).filter(function(v) { return v >= 0 })
    if (recent.length === 0) return -1
    return recent.reduce(function(a, b) { return a + b }, 0) / recent.length
  }
  readonly property int packetLoss: {
    if (recentPings.length === 0) return 0
    var lost = recentPings.filter(function(v) { return v < 0 }).length
    return Math.round(100 * lost / recentPings.length)
  }
  readonly property real pingJitter: Model.jitter(pingSamples)
  readonly property real pingMax: Math.max.apply(null, pingSamples.concat([-1]))
  property real dnsLookupMs: -2          // -2 = no sample yet, -1 = failed
  property real now: Date.now() / 1000

  readonly property string tooltip: {
    if (missing) return "WireGuard: no connection in NetworkManager"
    if (tunnels.length === 0) return "WireGuard"
    return tunnels.map(function(t) { return describe(t) }).join("\n")
  }

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  function refresh() {
    if (!statusProc.running) statusProc.running = true
  }

  function isTransitioning(tunnel) {
    return tunnel.state === "activating" || tunnel.state === "deactivating"
  }

  function noResponse(tunnel) {
    return tunnel.silent || (unreachable && tunnel.uuid === info.uuid)
  }

  function isBusy(tunnel) {
    return isTransitioning(tunnel) || (toggleProc.running && toggleProc.target === tunnel.uuid)
  }

  function stateText(tunnel) {
    if (missing) return "NO PROFILE"
    if (tunnel.state === "activating") return "CONNECTING…"
    if (tunnel.state === "deactivating") return "DISCONNECTING…"
    if (noResponse(tunnel)) return "NO RESPONSE"
    return tunnel.state === "activated" ? "CONNECTED" : "DISCONNECTED"
  }

  function errorFor(tunnel) {
    return tunnel.uuid === toggleProc.target ? lastError : ""
  }

  function describe(tunnel) {
    var error = errorFor(tunnel)
    if (error !== "") return tunnel.name + ": " + error
    if (unreachable && tunnel.uuid === info.uuid) return tunnel.name + ": no response from " + pingHost
    if (tunnel.silent) return tunnel.name + ": no response from the server"
    if (tunnel.state === "activated") return tunnel.name + ": connected" + (tunnel.address !== "" ? " (" + tunnel.address + ")" : "")
    return tunnel.name + ": " + stateText(tunnel).toLowerCase()
  }

  function select(tunnel) {
    selectedUuid = tunnel.uuid
    applyStatus(Model.pick(tunnels, selectedUuid, preferredConnection))
  }

  function moveSelection(delta) {
    if (!multiple) return
    var index = tunnels.findIndex(function(t) { return t.uuid === info.uuid })
    select(tunnels[Math.max(0, Math.min(tunnels.length - 1, index + delta))])
  }

  function toggleTunnel(tunnel) {
    if (missing || tunnel.uuid === "" || toggleProc.running) return
    var up = tunnel.state !== "activated"
    lastError = ""
    toggleProc.target = tunnel.uuid
    toggleProc.command = ["bash", "-c", Model.toggleScript, "bash", up ? "up" : "down", tunnel.uuid]
      .concat(up ? Model.conflicting(tunnels, tunnel) : [])
    toggleProc.running = true
    select(tunnel)
  }

  function applyStatus(next) {
    var t = Date.now() / 1000
    if (next.device !== "" && next.device === prevDevice && prevRx >= 0 && t > prevSampleTime) {
      downloadRate = Math.max(0, (next.rx - prevRx) / (t - prevSampleTime))
      uploadRate = Math.max(0, (next.tx - prevTx) / (t - prevSampleTime))
    } else {
      downloadRate = 0
      uploadRate = 0
    }
    if (next.device !== prevDevice || next.uuid !== info.uuid) {
      pingSamples = []
      failedPings = 0
      dnsLookupMs = -2
    }
    prevDevice = next.device
    prevRx = next.rx
    prevTx = next.tx
    prevSampleTime = t
    now = t
    info = next
  }

  function pushPing(ms) {
    failedPings = ms < 0 ? failedPings + 1 : 0
    // The chart covers popup-open probes only; background ones are spaced wider.
    if (!opened) return
    pingSamples = pingSamples.concat([ms]).slice(-pingHistory)
    lastPingAt = Date.now() / 1000
  }

  function copyToClipboard(value) {
    if (!value) return
    Quickshell.execDetached(["bash", "-c", 'printf %s "$1" | wl-copy', "bash", value])
  }

  onPreferredConnectionChanged: refresh()
  onPingHostChanged: {
    pingSamples = []
    failedPings = 0
  }
  onOpenedChanged: {
    if (!opened) return
    // The chart pauses while the popup is closed; don't join old samples to new ones.
    if (Date.now() / 1000 - lastPingAt > 10) pingSamples = []
    refresh()
  }

  IpcHandler {
    target: "marska.wireguard"

    function open(): void { root.open() }
    function close(): void { root.close() }
    function show(): void { root.open() }
    function hide(): void { root.close() }
    function toggle(): void { root.toggle() }
    function toggleTunnel(): void { root.toggleTunnel(root.info) }
    function toggleConnection(name: string): string {
      var tunnel = root.tunnels.find(function(t) { return t.name === name })
      if (!tunnel) return "No WireGuard connection named " + name
      if (toggleProc.running) return "Busy"
      root.toggleTunnel(tunnel)
      return "OK"
    }
    function refresh(): void { root.refresh() }
    function status(): string { return root.tooltip }
  }

  Process {
    id: statusProc
    command: ["bash", "-c", Model.statusScript, "bash"]
    stdout: StdioCollector { id: statusOut; waitForEnd: true }
    onExited: function(exitCode) {
      root.missing = exitCode !== 0
      var tunnels = Model.parseStatus(root.missing ? "" : statusOut.text)
      root.silenceHistory = Model.markSilent(root.silenceHistory, tunnels, Date.now() / 1000)
      root.tunnels = tunnels
      root.applyStatus(Model.pick(root.tunnels, root.selectedUuid, root.preferredConnection))
    }
  }

  Process {
    id: toggleProc
    property string target: ""
    stderr: StdioCollector { id: toggleErr; waitForEnd: true }
    onExited: function(exitCode) {
      if (exitCode !== 0) {
        var message = String(toggleErr.text || "").trim().replace(/^Error:\s*/, "")
        root.lastError = message !== "" ? message : "nmcli exited with code " + exitCode
        Quickshell.execDetached(["notify-send", "-u", "critical", "WireGuard", root.lastError])
      }
      root.refresh()
      settle.restart()
    }
  }

  Process {
    id: pingProc
    property string target: ""  // the tunnel probed; a late answer isn't the next one's
    command: ["env", "LC_ALL=C", "ping", "-n", "-c", "1", "-W", "1", root.pingHost]
    stdout: StdioCollector { id: pingOut; waitForEnd: true }
    onExited: function(exitCode) {
      if (target === root.info.uuid) root.pushPing(exitCode === 0 ? Model.parsePing(pingOut.text) : -1)
    }
  }

  Process {
    id: dnsProc
    property string target: ""
    command: ["resolvectl", "query", "--cache=no", "-i", root.info.device, root.dnsTestHost]
    stdout: StdioCollector { id: dnsOut; waitForEnd: true }
    onExited: function(exitCode) {
      if (target === root.info.uuid) root.dnsLookupMs = exitCode === 0 ? Model.parseDnsLookup(dnsOut.text) : -1
    }
  }

  // Every NM change prints a line; debounce them into one status read.
  // Restarts itself if nmcli monitor exits.
  Process {
    id: monitorProc
    running: true
    command: ["nmcli", "monitor"]
    stdout: SplitParser { onRead: function(line) { debounce.restart() } }
    onExited: restartMonitor.start()
  }

  Timer { id: restartMonitor; interval: 5000; onTriggered: monitorProc.running = true }
  // NM reports "connected" about half a second before it lists the address.
  Timer { id: debounce; interval: 300; onTriggered: { root.refresh(); settle.restart() } }
  Timer { id: settle; interval: 1200; onTriggered: root.refresh() }

  // 1.5 s while the popup is open (live rates), 5 s until a new tunnel answers,
  // otherwise a slow fallback.
  Timer {
    interval: root.opened ? 1500 : root.awaitingAnswer ? 5000 : Math.max(10, root.refreshIntervalSec) * 1000
    running: true
    repeat: true
    triggeredOnStart: true
    onTriggered: root.refresh()
  }

  Timer {
    interval: root.opened ? 2000 : 10000
    running: root.connected && root.pingHost !== ""
    repeat: true
    triggeredOnStart: true
    onTriggered: {
      if (pingProc.running) return
      pingProc.target = root.info.uuid
      pingProc.running = true
    }
  }

  Timer {
    interval: 5000
    running: root.opened && root.connected && root.info.device !== "" && root.info.dns !== ""
    repeat: true
    triggeredOnStart: true
    onTriggered: {
      if (dnsProc.running) return
      dnsProc.target = root.info.uuid
      dnsProc.running = true
    }
  }

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: "󰖂"
    dimmed: root.busy
    active: !root.busy && (!root.anyConnected || root.anyNoResponse || root.lastError !== "" || root.missing)
    tooltipText: root.opened ? "" : root.tooltip
    onPressed: function(buttonCode) {
      if (buttonCode === Qt.RightButton) root.toggleTunnel(root.info)
      else if (buttonCode === Qt.MiddleButton) root.refresh()
      else root.toggle()
    }
  }

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(380))
    contentHeight: panel.fittedContentHeight(column.implicitHeight)

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      onMoveRequested: function(dx, dy) { root.moveSelection(dy) }
      onActivateRequested: root.toggleTunnel(root.info)
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }
      onTextKey: function(t) {
        if (t === "r" || t === "R") root.refresh()
        else if (t === "w" || t === "W") root.toggleTunnel(root.info)
      }
    }

    Column {
      id: column
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.top: parent.top
      spacing: Style.space(12)

      // ---------- Tunnels: one row each, click to see the details below ----------
      Column {
        visible: root.multiple
        width: parent.width
        spacing: Style.space(4)

        // Counted rather than bound to the array, so a refresh updates the
        // rows in place instead of rebuilding them under the pointer.
        Repeater {
          model: root.multiple ? root.tunnels.length : 0
          TunnelRow {}
        }
      }

      // ---------- Hero, for a single tunnel: icon · connection + state · switch ----------
      Item {
        visible: !root.multiple
        width: parent.width
        implicitHeight: Math.max(heroIcon.implicitHeight, heroLabels.implicitHeight, powerSwitch.implicitHeight)

        Text {
          id: heroIcon
          textFormat: Text.PlainText
          text: "󰖂"
          color: root.bar.foreground
          font.family: root.bar.fontFamily
          font.pixelSize: Style.font.display
          opacity: root.connected ? 1.0 : 0.5
          anchors.left: parent.left
          anchors.verticalCenter: parent.verticalCenter
        }

        ToggleSwitch {
          id: powerSwitch
          interactive: !root.missing
          checked: root.connected || root.info.state === "activating"
          busy: root.isBusy(root.info)
          foreground: root.bar.foreground
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          onToggled: root.toggleTunnel(root.info)

          PanelToolTip {
            visible: powerSwitch.containsMouse
            text: root.connected ? "Disconnect VPN (w)" : "Connect VPN (w)"
            fontFamily: root.bar.fontFamily
          }
        }

        Column {
          id: heroLabels
          anchors.left: heroIcon.right
          anchors.leftMargin: Style.space(14)
          anchors.right: powerSwitch.left
          anchors.rightMargin: Style.space(12)
          anchors.verticalCenter: parent.verticalCenter
          spacing: Style.space(2)

          Text {
            textFormat: Text.PlainText
            width: parent.width
            text: root.info.name !== "" ? root.info.name : "WireGuard"
            color: root.bar.foreground
            font.family: root.bar.fontFamily
            font.pixelSize: Style.font.title
            font.bold: true
            elide: Text.ElideRight
          }

          Text {
            textFormat: Text.PlainText
            width: parent.width
            text: root.lastError !== "" ? root.lastError.toUpperCase() : root.stateText(root.info)
            color: root.lastError !== "" || root.noResponse(root.info) ? root.bar.urgent : Qt.darker(root.bar.foreground, 1.4)
            font.family: root.bar.fontFamily
            font.pixelSize: Style.font.caption
            font.bold: true
            font.letterSpacing: 1.2
            elide: Text.ElideRight
          }
        }
      }

      // ---------- Link stats ----------
      GridLayout {
        visible: root.connected
        width: parent.width
        columns: 4
        columnSpacing: Style.space(20)
        rowSpacing: Style.spacing.labelGap

        InfoLabel { text: "Ping" }
        DetailValue {
          text: root.pingSamples.length === 0 ? "--" : Model.formatMs(root.pingLatency)
          color: root.packetLoss > 0 ? root.bar.urgent : root.bar.foreground
          tooltipText: root.pingHost !== "" ? "Ping to " + root.pingHost + " through the tunnel" : ""
          hoverTip: true
        }
        InfoLabel { text: "Packet Loss" }
        DetailValue {
          text: root.pingSamples.length === 0 ? "--" : root.packetLoss + "%"
          color: root.packetLoss > 0 ? root.bar.urgent : root.bar.foreground
        }

        InfoLabel { text: "Receiving" }
        DetailValue { text: root.info.rx >= 0 ? Model.formatRate(root.downloadRate) : "--" }
        InfoLabel { text: "Sending" }
        DetailValue { text: root.info.tx >= 0 ? Model.formatRate(root.uploadRate) : "--" }

        InfoLabel { text: "Downloaded" }
        DetailValue { text: root.info.rx >= 0 ? Model.formatBytes(root.info.rx) : "--" }
        InfoLabel { text: "Uploaded" }
        DetailValue { text: root.info.tx >= 0 ? Model.formatBytes(root.info.tx) : "--" }

        InfoLabel { text: "IP Address" }
        DetailValue {
          text: root.info.address || "--"
          copyable: !!root.info.address
          tooltipText: "Copy IP"
        }
        InfoLabel { text: "Uptime" }
        DetailValue { text: root.info.since > 0 ? Model.formatDuration(root.now - root.info.since) : "--" }
      }

      // ---------- Ping history ----------
      // Last 2 min of pings, newest on the right, scaled from 0 so a steady
      // link reads as a flat line. Lost probes break the line with a red bar.
      Column {
        visible: root.connected && root.pingHost !== ""
        width: parent.width
        spacing: Style.spacing.labelGap

        Item {
          id: pingChart
          width: parent.width
          height: Style.space(36)
          clip: true

          readonly property var samples: root.pingSamples
          readonly property real lineWidth: Math.max(1, Style.space(1.5))
          readonly property real step: width / Math.max(1, root.pingHistory - 1)
          // Headroom above the worst sample; the floor keeps sub-ms LAN noise flat.
          readonly property real peak: Math.max(5, 1.15 * root.pingMax)

          function xAt(i) { return width - (samples.length - 1 - i) * step }
          function yAt(ms) { return lineWidth + (height - 2 * lineWidth) * (1 - ms / peak) }

          readonly property var segments: {
            var out = []
            var run = []
            for (var i = 0; i <= samples.length; i++) {
              if (i < samples.length && samples[i] >= 0) {
                run.push(Qt.point(xAt(i), yAt(samples[i])))
                continue
              }
              // A lone sample between losses has no neighbour; draw it as a dash.
              if (run.length === 1) run = [Qt.point(run[0].x - step / 2, run[0].y), Qt.point(run[0].x + step / 2, run[0].y)]
              if (run.length > 0) out.push(run)
              run = []
            }
            return out
          }

          Rectangle {
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.bottom: parent.bottom
            height: Style.spacing.hairline
            color: root.bar.foreground
            opacity: 0.15
          }

          Repeater {
            model: pingChart.samples.length
            Rectangle {
              visible: pingChart.samples[index] < 0
              x: pingChart.xAt(index) - width / 2
              width: Math.max(2, Style.space(2))
              height: pingChart.height
              color: root.bar.urgent
              opacity: 0.5
            }
          }

          Shape {
            anchors.fill: parent
            preferredRendererType: Shape.CurveRenderer

            ShapePath {
              strokeColor: root.bar.foreground
              strokeWidth: pingChart.lineWidth
              fillColor: "transparent"
              joinStyle: ShapePath.RoundJoin
              capStyle: ShapePath.RoundCap
              PathMultiline { paths: pingChart.segments }
            }
          }
        }

        Item {
          width: parent.width
          implicitHeight: chartSpan.implicitHeight

          InfoLabel {
            id: chartSpan
            anchors.left: parent.left
            text: "Last 2 min"
          }
          InfoLabel {
            anchors.right: parent.right
            visible: root.pingMax >= 0
            text: (root.pingJitter >= 0 ? "Jitter " + Model.formatMs(root.pingJitter) + " · " : "") + "Max " + Model.formatMs(root.pingMax)
          }
        }
      }

      // ---------- Peer (hidden while every tunnel is down) ----------
      PanelSeparator {
        visible: root.anyConnected && root.info.peerKey !== ""
        foreground: root.bar.foreground
      }

      Column {
        visible: root.anyConnected && root.info.peerKey !== ""
        width: parent.width
        spacing: Style.space(10)

        PanelSectionHeader {
          text: "PEER"
          foreground: root.bar.foreground
          fontFamily: root.bar.fontFamily
        }

        GridLayout {
          width: parent.width
          columns: 2
          columnSpacing: Style.space(20)
          rowSpacing: Style.spacing.labelGap

          InfoLabel { text: "Endpoint" }
          DetailValue {
            text: root.info.endpoint || "--"
            copyable: !!root.info.endpoint
            tooltipText: "Copy endpoint"
          }
          InfoLabel { text: "Allowed IPs"; Layout.alignment: Qt.AlignTop }
          DetailValue {
            text: root.info.allowedIps || "--"
            // Takes what the label leaves and wraps, however long the list is.
            Layout.preferredWidth: 1
            wrapMode: Text.WordWrap
          }
          InfoLabel { text: "Public Key" }
          DetailValue {
            text: Model.shortKey(root.info.peerKey)
            copyable: root.info.peerKey !== ""
            copyValue: root.info.peerKey
            tooltipText: "Copy full key"
          }
        }
      }

      // ---------- DNS ----------
      PanelSeparator {
        visible: root.connected && root.info.dns !== ""
        foreground: root.bar.foreground
      }

      Column {
        visible: root.connected && root.info.dns !== ""
        width: parent.width
        spacing: Style.space(10)

        PanelSectionHeader {
          text: "DNS"
          foreground: root.bar.foreground
          fontFamily: root.bar.fontFamily
        }

        GridLayout {
          width: parent.width
          columns: 4
          columnSpacing: Style.space(20)
          rowSpacing: Style.spacing.labelGap

          InfoLabel { text: "Server" }
          DetailValue {
            text: root.info.dns || "--"
            copyable: !!root.info.dns
            tooltipText: "Copy DNS address"
          }
          InfoLabel { text: "Lookup" }
          DetailValue {
            text: root.dnsLookupMs === -2 ? "--" : (root.dnsLookupMs < 0 ? "Failed" : Model.formatMs(root.dnsLookupMs))
            color: root.dnsLookupMs === -1 ? root.bar.urgent : root.bar.foreground
            tooltipText: "Time to resolve " + root.dnsTestHost + " through the tunnel"
            hoverTip: true
          }
        }
      }
    }
  }

  component TunnelRow: CursorSurface {
    id: row
    required property int index
    readonly property var tunnel: root.tunnels[index] || Model.emptyTunnel()
    readonly property string error: root.errorFor(tunnel)

    width: parent ? parent.width : 0
    implicitHeight: Math.max(rowLabels.implicitHeight, rowSwitch.implicitHeight) + Style.space(12)
    hasCursor: root.hoverIndex === index
    current: tunnel.uuid === root.info.uuid
    foreground: root.bar.foreground

    MouseArea {
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onEntered: root.hoverIndex = row.index
      onExited: if (root.hoverIndex === row.index) root.hoverIndex = -1
      onClicked: root.select(row.tunnel)
    }

    Column {
      id: rowLabels
      anchors.left: parent.left
      anchors.leftMargin: Style.space(10)
      anchors.right: rowSwitch.left
      anchors.rightMargin: Style.space(12)
      anchors.verticalCenter: parent.verticalCenter
      spacing: Style.space(2)

      Text {
        textFormat: Text.PlainText
        width: parent.width
        text: row.tunnel.name
        color: root.bar.foreground
        font.family: root.bar.fontFamily
        font.pixelSize: Style.font.body
        font.bold: true
        elide: Text.ElideRight
      }

      Text {
        textFormat: Text.PlainText
        width: parent.width
        text: row.error !== "" ? row.error.toUpperCase() : root.stateText(row.tunnel)
        color: row.error !== "" || root.noResponse(row.tunnel) ? root.bar.urgent : Qt.darker(root.bar.foreground, 1.4)
        font.family: root.bar.fontFamily
        font.pixelSize: Style.font.caption
        font.bold: true
        font.letterSpacing: 1.2
        elide: Text.ElideRight
      }
    }

    ToggleSwitch {
      id: rowSwitch
      anchors.right: parent.right
      anchors.rightMargin: Style.space(4)
      anchors.verticalCenter: parent.verticalCenter
      checked: row.tunnel.state === "activated" || row.tunnel.state === "activating"
      busy: root.isBusy(row.tunnel)
      foreground: root.bar.foreground
      onToggled: root.toggleTunnel(row.tunnel)
    }
  }

  component DetailValue: InfoValue {
    property bool copyable: false
    property bool hoverTip: false
    property string copyValue: text
    property string tooltipText: "Copy to clipboard"

    Layout.fillWidth: true
    horizontalAlignment: Text.AlignRight

    MouseArea {
      id: valueMouse
      anchors.fill: parent
      enabled: (copyable && parent.text !== "") || parent.hoverTip
      hoverEnabled: enabled
      cursorShape: copyable ? Qt.PointingHandCursor : Qt.ArrowCursor
      onClicked: if (copyable) root.copyToClipboard(parent.copyValue)
    }

    PanelToolTip {
      visible: valueMouse.enabled && valueMouse.containsMouse && tooltipText !== ""
      text: tooltipText
      fontFamily: root.bar.fontFamily
    }
  }

  component InfoLabel: Text {
    textFormat: Text.PlainText
    color: root.bar.foreground
    opacity: 0.6
    font.family: root.bar.fontFamily
    font.pixelSize: Style.font.bodySmall
  }

  component InfoValue: Text {
    textFormat: Text.PlainText
    color: root.bar.foreground
    font.family: root.bar.fontFamily
    font.pixelSize: Style.font.bodySmall
  }
}
