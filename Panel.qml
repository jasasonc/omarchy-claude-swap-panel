import QtQuick
import QtQuick.Controls
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Ui

Panel {
  id: root
  moduleName: "omarchy.agents"
  ipcTarget: "omarchy.agents"
  manageIpc: false

  readonly property color foreground: bar ? bar.foreground : Color.foreground
  readonly property color urgent: bar ? bar.urgent : Color.urgent
  readonly property color dim: Qt.darker(foreground, 1.55)
  readonly property color surface: Color.popups.background
  readonly property color track: Style.selectedFillFor(foreground, Color.accent)
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family

  readonly property var providers: usage.enabledProviders
  // The selection follows the provider, not the slot it happens to sit in: a
  // provider whose first scan lands while the panel is open would otherwise
  // shift the list underneath you and swap out what you were reading.
  property string selectedProviderId: ""
  readonly property int providerIndex: {
    for (var i = 0; i < providers.length; i++)
      if (providers[i].providerId === selectedProviderId) return i
    return 0
  }
  readonly property var provider: providers.length > 0 ? providers[providerIndex] : null

  property bool cursorActive: false

  // Countdowns and "updated" read this instead of Date.now() so the
  // panel keeps telling the truth while it sits open.
  property double nowMs: Date.now()

  readonly property var limits: limitWindows(provider)
  readonly property var models: modelRows(claudeProvider)
  readonly property var balance: provider ? (provider.balance || null) : null
  // A prepaid account runs low the way a subscription window fills up: the
  // last 10% of the funded credits lights the same alarm.
  readonly property bool balanceAlarming: !!balance && balance.funded > 0
    && balance.remaining / balance.funded <= 0.1
  // On the tab of an inactive claude-swap account, the Claude Code record of
  // the active account stands in for two things. The bar icon warns about the
  // account Claude Code uses now. The token charts come from the local session
  // files, which do not record the account, so every Claude tab shows the same
  // totals for all accounts.
  readonly property var claudeProvider: {
    if (provider && String(provider.providerId).indexOf("cswap-") === 0) {
      for (var i = 0; i < providers.length; i++)
        if (providers[i].providerId === "claude") return providers[i]
    }
    return provider
  }
  readonly property bool allAccountsStats: isClaudeTab(provider) && Number(usage.cswapStatus.accounts || 0) > 1
  readonly property var alarmHeadline: bindingWindow(claudeProvider)
  readonly property bool alarming: (!!alarmHeadline && alarmHeadline.percent >= 0.9) || balanceAlarming

  function clamp(v, lo, hi) { return Math.max(lo, Math.min(hi, v)) }
  function alpha(c, a) { return Qt.rgba(c.r, c.g, c.b, a) }

  function selectProvider(index) {
    if (providers.length === 0) return
    var wrapped = ((index % providers.length) + providers.length) % providers.length
    selectedProviderId = providers[wrapped].providerId
  }

  function refreshNow() {
    usage.refreshAll(true)
  }

  // ------------------------------------------------------- claude-swap switch
  //
  // From the keyboard, switching needs two presses of `s` within 3 seconds,
  // so reading another account never switches by accident. A click on the
  // switch button, which sits apart from the tabs, switches at once.

  property bool switchArmed: false
  property bool switchRunning: false
  // True after a real release of `s` while the switch is armed. Key repeat
  // sends more presses while the key is held, so a second press counts
  // only after a release that is not a repeat.
  property bool switchKeyReleased: false

  function canSwitch(p) {
    return !!p && Number(p.cswapNumber || 0) > 0 && !p.cswapActive
  }

  function switchLabel() {
    var name = root.provider ? String(root.provider.providerName || "") : ""
    if (root.switchRunning) return "Switching…"
    if (root.switchArmed) return "Press again to switch to " + name
    return "Switch Claude Code to " + name
  }

  // The `s` key: the first press arms, the second press switches. The
  // second press must come after the key was released, so a held key never
  // confirms a switch.
  function pressSwitch() {
    if (!canSwitch(root.provider) || root.switchRunning) return
    if (!root.switchArmed) {
      root.switchKeyReleased = false
      root.switchArmed = true
      return
    }
    if (!root.switchKeyReleased) return
    startSwitch()
  }

  function startSwitch() {
    var p = root.provider
    if (!canSwitch(p) || root.switchRunning) return
    root.switchArmed = false
    // `cswap-panel switch` runs cswap switch, shows the result with
    // notify-send, and updates the record of the active account. It gets the
    // account number only; it reads the name from the account files itself.
    root.switchRunning = switchRun.start(usage.panelCommand.concat(
      ["switch", String(Number(p.cswapNumber))]))
  }

  Timer {
    interval: 3000
    running: root.switchArmed
    onTriggered: root.switchArmed = false
  }

  // A switch runs cswap and can wait on a login, so it gets a generous
  // deadline. The runner stops it after that, rather than leaving the button
  // stuck on "Switching…" forever.
  LimitedProcess {
    id: switchRun
    label: "cswap-panel switch"
    panelScript: usage.panelScript
    environment: usage.closedEnv
    timeoutSec: 180
    maxOut: 65536
    maxErr: 65536
    onDone: (ok, exitCode, output) => {
      root.switchRunning = false
      usage.runCswapBridge()
      // The account you switched to is now the active Claude Code tab. Fresh
      // limits for it come from a limits-only collector run (under a second).
      if (ok) {
        root.selectedProviderId = "claude"
        usage.runUpdate("limits", ["claude"])
      }
    }
  }

  // ------------------------------------------------------- claude-swap setup
  //
  // Adding an account needs a browser login, so it runs in a terminal. The
  // script updates the account tabs itself when it ends.

  readonly property string addAccountScript: decodeURIComponent(String(Qt.resolvedUrl("bin/cswap-add-account")).replace(/^file:\/\//, ""))
  readonly property string installCommand: "uv tool install claude-swap"
  property bool installCommandCopied: false

  function isClaudeTab(p) {
    return !!p && (p.providerId === "claude" || String(p.providerId).indexOf("cswap-") === 0)
  }

  function canAddAccount(p) {
    return isClaudeTab(p) && usage.cswapState !== "" && usage.cswapState !== "missing"
  }

  // The button shows on the active account's tab only; `a` works on every Claude tab.
  function showAddAccountButton(p) {
    return canAddAccount(p) && p.providerId === "claude"
  }

  function setupNeeded(p) {
    return isClaudeTab(p) && (usage.cswapState === "missing" || usage.cswapState === "no-accounts")
  }

  // The terminal runs `env -i` itself, with no shell before it, so the
  // script starts with a closed environment whatever environment the
  // terminal has. The plugin cannot close the environment of the terminal
  // itself: `omarchy launch terminal` gives that start to the session.
  function addAccountCommand() {
    var command = ["/usr/bin/omarchy", "launch", "terminal", "/usr/bin/env", "-i",
                   "HOME=" + usage.home, "PATH=/usr/bin:/bin", "TERM=xterm-256color", "LANG=C.UTF-8"]
    if (usage.closedEnv.XDG_RUNTIME_DIR) command.push("XDG_RUNTIME_DIR=" + usage.closedEnv.XDG_RUNTIME_DIR)
    if (usage.closedEnv.WAYLAND_DISPLAY) command.push("WAYLAND_DISPLAY=" + usage.closedEnv.WAYLAND_DISPLAY)
    if (usage.closedEnv.CLAUDE_CONFIG_DIR) command.push("CLAUDE_CONFIG_DIR=" + usage.closedEnv.CLAUDE_CONFIG_DIR)
    command.push("/usr/bin/bash", "-p", root.addAccountScript)
    return command
  }

  function addAccount() {
    if (!canAddAccount(root.provider) || usage.home === "") return
    root.close()
    Quickshell.execDetached({
      command: root.addAccountCommand(),
      environment: usage.closedEnv,
      clearEnvironment: true
    })
  }

  function copyInstallCommand() {
    Quickshell.execDetached({
      command: ["/usr/bin/wl-copy", root.installCommand],
      environment: usage.closedEnv,
      clearEnvironment: true
    })
    root.installCommandCopied = true
  }

  Timer {
    interval: 2000
    running: root.installCommandCopied
    onTriggered: root.installCommandCopied = false
  }

  // ---------------------------------------------------------------- limits
  //
  // Both providers report the same two shapes: a short rolling session window
  // and a long weekly one. Everything below normalizes them into one record so
  // the meters and the hero speak a single language.

  // Collectors spell windows out ("Session (5-hour)") or abbreviate them
  // ("5h window", "30m window"). Both have to land on the same record.
  function windowIsLong(text) {
    return text.indexOf("week") >= 0 || text.indexOf("7-day") >= 0 || text.indexOf("seven") >= 0
      || text.indexOf("month") >= 0 || text.indexOf("30-day") >= 0
  }

  function windowSpanMs(label) {
    var text = String(label || "").toLowerCase()
    if (text.indexOf("month") >= 0 || text.indexOf("30-day") >= 0) return 30 * 24 * 3600 * 1000
    if (windowIsLong(text)) return 7 * 24 * 3600 * 1000
    var hours = text.match(/(\d+)\s*-?\s*h(?:our)?\b/)
    if (hours) return Number(hours[1]) * 3600 * 1000
    var minutes = text.match(/(\d+)\s*-?\s*m(?:in(?:ute)?s?)?\b/)
    if (minutes) return Number(minutes[1]) * 60 * 1000
    return 0
  }

  function windowTitle(label) {
    var text = String(label || "").toLowerCase()
    if (text.indexOf("month") >= 0) return "Monthly"
    if (windowIsLong(text)) return "Weekly"
    if (text.indexOf("session") >= 0 || windowSpanMs(label) > 0) return "Session"
    var plain = String(label || "").replace(/\s*\(.*\)\s*/, "").trim()
    return plain === "" ? "Limit" : plain
  }

  // A collector that already knows which window a limit belongs to says so,
  // and that beats reading it back out of the label: a model-scoped limit is
  // titled after its model, and a name like "Opus 5 (1M context)" would parse
  // as a one-minute window.
  function limitWindow(label, percent, resetAt, title) {
    return {
      title: String(title || "") !== "" ? String(title) : windowTitle(label),
      percent: Number(percent),
      resetAt: String(resetAt || "")
    }
  }

  function limitWindows(p) {
    if (!p) return []
    var out = []
    var list = p.limits || []
    for (var i = 0; i < list.length; i++) {
      var entry = list[i] || {}
      var percent = Number(entry.percent)
      if (percent >= 0) out.push(limitWindow(entry.label, percent, entry.resetsAt, entry.title))
    }
    return out
  }

  // The window that decides how much room is left — the fullest one, since
  // that is what stops the next prompt.
  function bindingWindow(p) {
    var windows = limitWindows(p)
    var best = null
    for (var i = 0; i < windows.length; i++) {
      if (!best || windows[i].percent > best.percent) best = windows[i]
    }
    return best
  }

  function resetMsFor(w) {
    if (!w || w.resetAt === "") return -1
    var ms = new Date(w.resetAt).getTime()
    return isFinite(ms) ? ms - root.nowMs : -1
  }

  function formatDuration(ms) {
    if (!(ms > 0)) return "now"
    var minutes = Math.floor(ms / 60000)
    var hours = Math.floor(minutes / 60)
    var days = Math.floor(hours / 24)
    if (days > 0) return days + "d " + (hours % 24) + "h"
    if (hours > 0) return hours + "h " + (minutes % 60) + "m"
    return Math.max(1, minutes) + "m"
  }

  // ---------------------------------------------------------------- balance
  //
  // Prepaid agents report a credit ledger instead of rate-limit windows: the
  // record's balance object carries remaining, funded, and spent amounts.

  function currencyPrefix(currency) {
    var code = String(currency || "USD").toUpperCase()
    if (code === "USD") return "$"
    if (code === "EUR") return "€"
    if (code === "GBP") return "£"
    return code + " "
  }

  function formatMoney(value, currency) {
    var amount = Number(value)
    if (!isFinite(amount)) amount = 0
    return currencyPrefix(currency) + amount.toFixed(2)
  }

  function balanceDetailText(b) {
    if (!b || !(b.funded > 0)) return ""
    var text = formatMoney(b.spent, b.currency) + " spent of " + formatMoney(b.funded, b.currency) + " funded"
    if (b.estimated) text += " · estimated"
    return text
  }

  // ---------------------------------------------------------------- content

  // The plan you pay for, under the name of the tool it pays for. Limits live
  // in their own section; the hero just says what this is.
  function heroMeta(p) {
    if (!p) return ""
    var suffix = p.cswapActive ? " · active" : ""
    if (String(p.usageStatusText || "") !== "") return p.usageStatusText + suffix
    var tier = String(p.tierLabel || "")
    var meta = tier === "" ? "Subscription" : tier.charAt(0).toUpperCase() + tier.slice(1)
    return p.cswapActive ? meta + " · active" : meta
  }

  // Local calendar date, recomputed from nowMs so a panel left open across
  // midnight moves the "Today" row with the clock.
  function todayDate() {
    var now = new Date(root.nowMs)
    return now.getFullYear()
      + "-" + String(now.getMonth() + 1).padStart(2, "0")
      + "-" + String(now.getDate()).padStart(2, "0")
  }

  function dayName(date) {
    var parsed = new Date(String(date || "") + "T00:00:00")
    if (isNaN(parsed.getTime())) return String(date || "")
    return ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"][parsed.getDay()]
  }

  function dayLabel(date, today) {
    if (today) return "Today"
    return dayName(date)
  }

  function dayTooltip(day, today) {
    if (!day) return ""
    var parsed = new Date(String(day.date) + "T00:00:00")
    var label = isNaN(parsed.getTime())
      ? String(day.date)
      : dayName(day.date) + " " + (parsed.getMonth() + 1) + "/" + parsed.getDate()
    var text = label + " · " + usage.formatTokenCount(Number(day.messageCount || 0)) + " tokens"
    // Prompt and session counts only exist for today, so they ride along here
    // instead of taking a section of their own. Billing-API agents never
    // count prompts, and "0 prompts" would read as a quiet day, not a gap.
    var stats = claudeProvider
    if (today && stats && stats.hasPromptStats !== false)
      text += " · " + Number(stats.todayPrompts || 0) + " prompts · "
        + Number(stats.todaySessions || 0) + " sessions"
    return text
  }

  function weekPeak(p) {
    var days = p ? (p.recentDays || []) : []
    var peak = 0
    for (var i = 0; i < days.length; i++) peak = Math.max(peak, Number(days[i].messageCount || 0))
    return peak
  }

  function modelRows(p) {
    var usageByModel = p ? (p.modelUsage || {}) : {}
    var rows = []
    for (var id in usageByModel) {
      var bucket = usageByModel[id] || {}
      var input = Number(bucket.inputTokens || 0)
      var output = Number(bucket.outputTokens || 0)
      var cacheRead = Number(bucket.cacheReadInputTokens || 0)
      var cacheWrite = Number(bucket.cacheCreationInputTokens || 0)
      rows.push({
        name: usage.friendlyModelName(id),
        total: input + output + cacheRead + cacheWrite,
        input: input,
        output: output,
        cacheRead: cacheRead,
        cacheWrite: cacheWrite
      })
    }
    rows.sort(function(a, b) { return b.total - a.total })
    return rows.slice(0, 4)
  }

  function modelTooltip(row) {
    if (!row) return ""
    return "In " + usage.formatTokenCount(row.input)
      + " · out " + usage.formatTokenCount(row.output)
      + " · cache read " + usage.formatTokenCount(row.cacheRead)
      + " · cache write " + usage.formatTokenCount(row.cacheWrite)
  }

  // Agents that ship a white mark carry an `assets/<id>-light.svg` twin for
  // light surfaces; marks that work on both (Claude's brand-orange) ship one
  // file. The luminance check decides which candidate to try first.
  function colorChannelLuminance(value) {
    var channel = Number(value)
    if (!isFinite(channel)) return 0
    return channel <= 0.03928 ? channel / 12.92 : Math.pow((channel + 0.055) / 1.055, 2.4)
  }

  function colorLuminance(color) {
    return 0.2126 * colorChannelLuminance(color.r)
      + 0.7152 * colorChannelLuminance(color.g)
      + 0.0722 * colorChannelLuminance(color.b)
  }

  // Marks resolve by convention, so a new agent's data file needs nothing
  // from this panel: assets/<id>.svg if it ships one, the module's bar glyph
  // if it doesn't.
  function iconCandidatesForProvider(p, surfaceColor) {
    if (!p) return []
    // claude-swap account tabs use the Claude mark.
    var markId = String(p.providerId).indexOf("cswap-") === 0 ? "claude" : p.providerId
    var candidates = []
    if (colorLuminance(surfaceColor || Color.background) >= 0.5)
      candidates.push(Qt.resolvedUrl("assets/" + markId + "-light.svg"))
    candidates.push(Qt.resolvedUrl("assets/" + markId + ".svg"))
    return candidates
  }

  // Nothing to report, nothing in the bar: Bar.qml collapses a slot whose item
  // is invisible, so the icon appears the moment the first scan finds usage and
  // stays away entirely on a machine that has never run either CLI.
  visible: providers.length > 0
  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  onProviderIndexChanged: {
    switchArmed = false
    if (panelFlick) panelFlick.contentY = 0
  }
  onOpenedChanged: if (!opened) {
    switchArmed = false
  } else {
    cursorActive = false
    nowMs = Date.now()
    if (panelFlick) panelFlick.contentY = 0
    usage.refreshLimits()
    Qt.callLater(function() { keyCatcher.forceActiveFocus() })
  }

  Main {
    id: usage
    settings: root.settings
  }

  // Cheap enough to keep running: it only re-evaluates text bindings, and a
  // stale "resets in 2h" on a panel that is open is worse than a timer.
  Timer {
    interval: 30000
    running: root.opened
    repeat: true
    onTriggered: root.nowMs = Date.now()
  }

  ShellIpc {
    target: root.ipcTarget
    function open(): void { root.open() }
    function close(): void { root.close() }
    function show(): void { root.open() }
    function hide(): void { root.close() }
    function toggle(): void { root.toggle() }
    function refresh(): string { root.refreshNow(); return "ok" }
    function next(): string { root.selectProvider(root.providerIndex + 1); return "ok" }
  }

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: "󱚣"
    active: root.alarming
    onPressed: function(buttonCode) {
      // The right button does nothing.
      if (buttonCode === Qt.RightButton) return
      if (buttonCode === Qt.MiddleButton) root.selectProvider(root.providerIndex + 1)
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
    // Taller than the control panels on purpose: this one is a dashboard, and
    // the whole point is reading limits and history without scrolling.
    contentHeight: panel.fittedContentHeight(column.implicitHeight, Style.space(640))

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent

      onMoveRequested: function(dx, dy) {
        if (dx !== 0) {
          root.cursorActive = true
          root.selectProvider(root.providerIndex + dx)
        }
        if (dy !== 0)
          panelFlick.contentY = root.clamp(panelFlick.contentY + dy * Style.space(56), 0,
                                           Math.max(0, panelFlick.contentHeight - panelFlick.height))
      }
      // PanelKeyCatcher handles presses only, so releases arrive here. Key
      // repeat also sends releases, with isAutoRepeat set: they do not count.
      Keys.onReleased: function(event) {
        if (event.key === Qt.Key_S && !event.isAutoRepeat && root.switchArmed)
          root.switchKeyReleased = true
      }
      onActivateRequested: root.refreshNow()
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }
      onTextKey: function(t) {
        if (t === "r" || t === "R") {
          root.refreshNow()
        } else if (t === "s" || t === "S") {
          root.pressSwitch()
        } else if (t === "a" || t === "A") {
          root.addAccount()
        } else if ((t === "c" || t === "C") && usage.cswapState === "missing" && root.isClaudeTab(root.provider)) {
          root.copyInstallCommand()
        } else if (t >= "1" && t <= "9") {
          var index = Number(t) - 1
          if (index < root.providers.length) {
            root.cursorActive = true
            root.selectProvider(index)
          }
        }
      }

      Flickable {
        id: panelFlick
        anchors.fill: parent
        contentWidth: width
        contentHeight: column.implicitHeight
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        flickableDirection: Flickable.VerticalFlick
        interactive: contentHeight > height
        ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }

        Column {
          id: column
          width: panelFlick.width
          spacing: Style.space(12)

          // ---------- Hero: provider mark · name · plan ----------
          PanelHero {
            id: hero
            visible: !!root.provider
            width: parent.width
            title: root.provider ? root.provider.providerName : ""
            meta: root.heroMeta(root.provider)
            foreground: root.foreground
            fontFamily: root.fontFamily

            // Add account sits at the top of the active account's tab, apart
            // from the limits and charts. `a` works on every Claude tab.
            trailingControl: Component {
              KeyButton {
                visible: root.showAddAccountButton(root.provider)
                width: implicitWidth
                label: "+ Add"
                keys: "a"
                tooltipText: "Add a claude-swap account"
                enabled: !root.switchRunning
                onClicked: root.addAccount()
              }
            }

            iconComponent: Component {
              Item {
                id: heroMark
                property var candidates: root.iconCandidatesForProvider(root.provider, root.surface)
                // Provider objects are rebuilt on every refresh, which churns the
                // array's identity without changing its content. Restart the fallback
                // walk only when the URLs change: re-pointing source at a URL whose
                // load already failed emits no statusChanged, so an identity-only
                // reset would strand the walker on a missing -light twin.
                property string candidatesKey: candidates.join("\n")
                property int candidateIndex: 0
                onCandidatesKeyChanged: candidateIndex = 0

                width: Style.font.display
                height: Style.font.display

                Image {
                  id: heroMarkImage
                  anchors.fill: parent
                  source: heroMark.candidateIndex < heroMark.candidates.length ? heroMark.candidates[heroMark.candidateIndex] : ""
                  sourceSize.width: Style.font.display * 2
                  sourceSize.height: Style.font.display * 2
                  fillMode: Image.PreserveAspectFit
                  // Advancing source from inside its own status change trips the
                  // binding-loop detector; defer the step one tick.
                  onStatusChanged: if (status === Image.Error && heroMark.candidateIndex < heroMark.candidates.length)
                    Qt.callLater(function() { heroMark.candidateIndex++ })
                }

                Text {
                  textFormat: Text.PlainText
                  anchors.centerIn: parent
                  visible: heroMarkImage.status !== Image.Ready
                  text: button.text
                  color: root.foreground
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.display
                }
              }
            }
          }

          Text {
            visible: root.providers.length === 0
            width: parent.width
            topPadding: Style.space(24)
            text: "No AI coding subscriptions found.\nAgents show up here once you've used them."
            color: root.dim
            font.family: root.fontFamily
            font.pixelSize: Style.font.body
            horizontalAlignment: Text.AlignHCenter
            wrapMode: Text.WordWrap
          }

          // ---------- Provider switch ----------
          Grid {
            id: providerSwitch
            visible: root.providers.length > 1
            // A 1 px inset keeps the outer tab borders inside the clip.
            x: 1
            width: parent.width - 2
            spacing: Style.spacing.md
            // Past three tabs, split them over two rows so names stay readable.
            columns: root.providers.length > 3 ? Math.ceil(root.providers.length / 2) : Math.max(1, root.providers.length)

            readonly property real cellWidth: root.providers.length > 0
              ? (width - spacing * (columns - 1)) / columns
              : 0

            Repeater {
              model: root.providers

              Button {
                required property var modelData
                required property int index

                width: providerSwitch.cellWidth
                text: modelData.providerName
                selected: index === root.providerIndex
                hasCursor: root.cursorActive && index === root.providerIndex
                bordered: true
                foreground: root.foreground
                fontFamily: root.fontFamily
                fontSize: Style.font.bodySmall
                verticalPadding: Style.spacing.controlPaddingY
                onClicked: {
                  root.cursorActive = true
                  root.selectProvider(index)
                }
                onHovered: function(isHovered) { if (isHovered) root.cursorActive = true }
              }
            }
          }

          // ---------- Status ----------
          BorderSurface {
            visible: !!root.provider && String(root.provider.usageStatusText || "") !== ""
            width: parent.width
            implicitHeight: statusText.implicitHeight + Style.spacing.xl * 2
            color: root.alpha(root.urgent, 0.10)
            borderSpec: Border.flat(root.alpha(root.urgent, 0.35), 1)
            radius: Style.cornerRadius

            Text {
              id: statusText
              textFormat: Text.PlainText
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              anchors.leftMargin: Style.space(12)
              anchors.rightMargin: Style.space(12)
              text: root.provider ? String(root.provider.authHelpText || "") : ""
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              wrapMode: Text.WordWrap
            }
          }

          // ---------- claude-swap: setup help ----------
          BorderSurface {
            visible: root.setupNeeded(root.provider)
            width: parent.width
            implicitHeight: setupColumn.implicitHeight + Style.spacing.xl * 2
            color: root.alpha(root.foreground, 0.05)
            borderSpec: Border.flat(root.alpha(root.foreground, 0.25), 1)
            radius: Style.cornerRadius

            Column {
              id: setupColumn
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              anchors.leftMargin: Style.space(12)
              anchors.rightMargin: Style.space(12)
              spacing: Style.space(10)

              Text {
                textFormat: Text.PlainText
                width: parent.width
                text: usage.cswapState === "missing"
                  ? "Install claude-swap to see the usage of all your Claude accounts and to switch between them. Run this command in a terminal:"
                  : "claude-swap has no accounts. Add the account that Claude Code uses now, then your other accounts."
                color: root.foreground
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
                wrapMode: Text.WordWrap
              }

              Flow {
                visible: usage.cswapState === "missing"
                width: parent.width
                spacing: Style.spacing.md

                KeyCap {
                  height: copyButton.height
                  keys: root.installCommand
                }

                KeyButton {
                  id: copyButton
                  width: implicitWidth
                  label: root.installCommandCopied ? "Copied" : "Copy"
                  keys: "c"
                  onClicked: root.copyInstallCommand()
                }
              }
            }
          }

          // ---------- Balance / limits ----------
          PanelSeparator {
            visible: balanceSection.visible || limitsSection.visible
            foreground: root.foreground
          }

          Column {
            id: balanceSection
            visible: !!root.balance
            width: parent.width
            spacing: Style.space(10)

            // The meter shows what is left, not what is used: a prepaid
            // account drains toward empty rather than filling toward a cap.
            readonly property real ratio: root.balance && root.balance.funded > 0
              ? root.clamp(root.balance.remaining / root.balance.funded, 0, 1)
              : -1

            PanelSectionHeader {
              width: parent.width
              text: "BALANCE"
              foreground: root.foreground
              fontFamily: root.fontFamily
            }

            Item {
              width: parent.width
              implicitHeight: Math.max(balanceLabel.implicitHeight, balanceValue.implicitHeight)

              Text {
                id: balanceLabel
                text: "Prepaid credits"
                color: root.foreground
                font.family: root.fontFamily
                font.pixelSize: Style.font.body
                anchors.left: parent.left
                anchors.verticalCenter: parent.verticalCenter
              }

              Text {
                id: balanceValue
                textFormat: Text.PlainText
                text: root.balance ? root.formatMoney(root.balance.remaining, root.balance.currency) : ""
                color: root.balanceAlarming ? root.urgent : root.foreground
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
              }
            }

            Meter {
              visible: balanceSection.ratio >= 0
              width: parent.width
              value: balanceSection.ratio
              alarming: root.balanceAlarming
            }

            Text {
              textFormat: Text.PlainText
              visible: text !== ""
              width: parent.width
              text: root.balanceDetailText(root.balance)
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
            }
          }

          Column {
            id: limitsSection
            visible: root.limits.length > 0
            width: parent.width
            spacing: Style.space(10)

            PanelSectionHeader {
              text: "LIMITS"
              foreground: root.foreground
              fontFamily: root.fontFamily
            }

            Repeater {
              model: root.limits

              LimitRow {
                required property var modelData
                width: limitsSection.width
                window: modelData
              }
            }
          }

          // ---------- claude-swap: switch account ----------
          PanelSeparator {
            visible: switchButton.visible
            foreground: root.foreground
          }

          // One click switches; from the keyboard it takes `s` then `s`.
          // A 1 px inset keeps the side borders inside the clip.
          KeyButton {
            id: switchButton
            visible: root.canSwitch(root.provider)
            x: 1
            width: parent.width - 2
            label: root.switchLabel()
            keys: root.switchRunning ? "" : (root.switchArmed ? "s" : "s s")
            selected: root.switchArmed
            emphasized: root.switchArmed
            enabled: !root.switchRunning
            onClicked: root.startSwitch()
          }

          // ---------- Usage ----------
          PanelSeparator {
            visible: usageSection.visible
            foreground: root.foreground
          }

          Column {
            id: usageSection
            visible: !!root.claudeProvider && root.claudeProvider.recentDays && root.claudeProvider.recentDays.length > 0
            width: parent.width
            spacing: Style.spacing.md

            readonly property var days: root.claudeProvider ? (root.claudeProvider.recentDays || []) : []
            readonly property real peak: Math.max(1, root.weekPeak(root.claudeProvider))

            PanelSectionHeader {
              width: parent.width
              text: root.allAccountsStats ? "TOKENS BY DAY · ALL ACCOUNTS" : "TOKENS BY DAY"
              foreground: root.foreground
              fontFamily: root.fontFamily
            }

            Repeater {
              model: usageSection.days

              DayRow {
                required property var modelData
                required property int index

                width: usageSection.width
                day: modelData
                ratio: Number(modelData.messageCount || 0) / usageSection.peak
                // By date, not by position: the Claude stats-cache fallback can
                // hand us a window that stops short of today.
                today: String(modelData.date || "") === root.todayDate()
              }
            }
          }

          // ---------- Models ----------
          PanelSeparator {
            visible: modelSection.visible
            foreground: root.foreground
          }

          Column {
            id: modelSection
            visible: root.models.length > 0
            width: parent.width
            spacing: Style.spacing.md

            PanelSectionHeader {
              width: parent.width
              text: root.allAccountsStats ? "TOKENS BY MODEL · ALL ACCOUNTS" : "TOKENS BY MODEL"
              foreground: root.foreground
              fontFamily: root.fontFamily
            }

            Repeater {
              model: root.models

              ModelRow {
                required property var modelData
                width: modelSection.width
                row: modelData
                // Scaled to the heaviest model, so the top row is always full —
                // the same scale-to-peak the weekly chart uses for its busiest day.
                share: modelData.total / Math.max(1, root.models[0].total)
              }
            }
          }
        }
      }
    }
  }

  // A bordered button with its label and the key that does the same.
  component KeyButton: Button {
    id: keyButton
    property string label: ""
    property string keys: ""
    property bool emphasized: false

    implicitWidth: keyButtonRow.implicitWidth + horizontalPadding * 2 + 2
    implicitHeight: keyButtonRow.implicitHeight + verticalPadding * 2 + 2
    height: implicitHeight
    bordered: true
    opacity: enabled ? 1 : 0.6
    foreground: emphasized ? root.urgent : root.foreground
    fontFamily: root.fontFamily
    verticalPadding: Style.spacing.controlPaddingY

    Row {
      id: keyButtonRow
      anchors.centerIn: parent
      spacing: Style.spacing.md

      Text {
        textFormat: Text.PlainText
        anchors.verticalCenter: parent.verticalCenter
        text: keyButton.label
        color: keyButton.emphasized ? root.urgent : root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.bodySmall
        font.bold: keyButton.emphasized
      }

      KeyCap {
        visible: keyButton.keys !== ""
        anchors.verticalCenter: parent.verticalCenter
        keys: keyButton.keys
      }
    }
  }

  // A key or a command, drawn like inline code.
  component KeyCap: Rectangle {
    id: keyCap
    property string keys: ""

    implicitWidth: keyCapText.implicitWidth + Style.space(10)
    implicitHeight: keyCapText.implicitHeight + Style.space(4)
    radius: Style.space(3)
    color: root.alpha(root.foreground, 0.10)
    border.width: 1
    border.color: root.alpha(root.foreground, 0.25)

    Text {
      id: keyCapText
      anchors.centerIn: parent
      textFormat: Text.PlainText
      text: keyCap.keys
      color: root.foreground
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
    }
  }

  // A limit window: label and percentage, meter, and reset countdown.
  component LimitRow: Column {
    id: limitRow
    property var window: null

    readonly property bool alarming: window && window.percent >= 0.9

    spacing: Style.space(6)

    Item {
      width: parent.width
      implicitHeight: Math.max(limitLabel.implicitHeight, limitValue.implicitHeight)

      Text {
        id: limitLabel
        textFormat: Text.PlainText
        // A model-scoped window is titled after its model, and those names run
        // long enough to reach the percentage, so the title gives way first.
        text: limitRow.window ? limitRow.window.title : ""
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.body
        elide: Text.ElideRight
        anchors.left: parent.left
        anchors.right: limitValue.left
        anchors.rightMargin: Style.spacing.sm
        anchors.verticalCenter: parent.verticalCenter
      }

      Text {
        id: limitValue
        textFormat: Text.PlainText
        text: limitRow.window && limitRow.window.percent >= 0
          ? Math.round(limitRow.window.percent * 100) + "%"
          : "—"
        color: limitRow.alarming ? root.urgent : root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
      }
    }

    Meter {
      width: parent.width
      value: limitRow.window ? limitRow.window.percent : -1
      alarming: limitRow.alarming
    }

    Text {
      id: resetText
      textFormat: Text.PlainText
      width: parent.width
      text: {
        var remainingMs = root.resetMsFor(limitRow.window)
        return remainingMs > 0 ? "Resets in " + root.formatDuration(remainingMs) : ""
      }
      color: root.dim
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
    }
  }

  // Rounded track showing the percentage of the allowance used.
  component Meter: Item {
    id: meter
    property real value: -1
    property bool alarming: false
    property real thickness: Math.max(Style.space(4), Math.round(Style.spacing.controlHeight * 0.14))

    implicitHeight: thickness

    Rectangle {
      id: meterTrack
      anchors.fill: parent
      radius: height / 2
      color: root.track
    }

    Rectangle {
      anchors.left: meterTrack.left
      anchors.verticalCenter: meterTrack.verticalCenter
      height: meterTrack.height
      radius: meterTrack.radius
      width: meterTrack.width * root.clamp(meter.value, 0, 1)
      color: meter.alarming ? root.urgent : root.foreground

      Behavior on width {
        NumberAnimation { duration: 160; easing.type: Easing.OutCubic }
      }
    }

  }

  // One row per day: label, bar, tokens. Today is picked out in full
  // foreground so the week reads as a run-up to right now.
  component DayRow: Item {
    id: dayRow
    property var day: null
    property real ratio: 0
    property bool today: false

    implicitHeight: Math.max(dayLabel.implicitHeight, dayValue.implicitHeight) + Style.spacing.sm

    Text {
      id: dayLabel
      textFormat: Text.PlainText
      text: root.dayLabel(dayRow.day ? dayRow.day.date : "", dayRow.today)
      color: dayRow.today ? root.foreground : root.dim
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      font.bold: dayRow.today
      anchors.left: parent.left
      anchors.verticalCenter: parent.verticalCenter
      width: Style.space(52)
    }

    Rectangle {
      id: dayTrack
      anchors.left: dayLabel.right
      anchors.right: dayValue.left
      anchors.leftMargin: Style.space(8)
      anchors.rightMargin: Style.space(10)
      anchors.verticalCenter: parent.verticalCenter
      height: Math.max(Style.space(4), Math.round(Style.spacing.controlHeight * 0.14))
      radius: height / 2
      color: root.track

      Rectangle {
        anchors.left: parent.left
        anchors.verticalCenter: parent.verticalCenter
        height: parent.height
        radius: parent.radius
        width: parent.width * root.clamp(dayRow.ratio, 0, 1)
        color: dayRow.today ? root.foreground : root.alpha(root.foreground, 0.55)

        Behavior on width {
          NumberAnimation { duration: 160; easing.type: Easing.OutCubic }
        }
      }
    }

    Text {
      id: dayValue
      textFormat: Text.PlainText
      text: usage.formatTokenCount(dayRow.day ? Number(dayRow.day.messageCount || 0) : 0)
      color: dayRow.today ? root.foreground : root.dim
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      font.bold: true
      horizontalAlignment: Text.AlignRight
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      width: Style.space(52)
    }

    MouseArea {
      id: dayHover
      anchors.fill: parent
      hoverEnabled: true
      acceptedButtons: Qt.NoButton
    }

    PanelToolTip {
      visible: dayHover.containsMouse
      text: root.dayTooltip(dayRow.day, dayRow.today)
      fontFamily: root.fontFamily
    }
  }

  // Model rows read as a table: the share bar fills the row behind the label
  // instead of stacking under it, which keeps the whole dashboard on one screen.
  component ModelRow: Item {
    id: modelRow
    property var row: null
    property real share: 0

    implicitHeight: modelName.implicitHeight + Style.spacing.lg

    Rectangle {
      anchors.fill: parent
      radius: Style.cornerRadius
      color: root.alpha(root.foreground, 0.05)
    }

    Rectangle {
      anchors.left: parent.left
      anchors.top: parent.top
      anchors.bottom: parent.bottom
      width: parent.width * root.clamp(modelRow.share, 0, 1)
      radius: Style.cornerRadius
      color: root.alpha(root.foreground, 0.14)

      Behavior on width {
        NumberAnimation { duration: 160; easing.type: Easing.OutCubic }
      }
    }

    Text {
      id: modelName
      textFormat: Text.PlainText
      text: modelRow.row ? modelRow.row.name : ""
      color: root.foreground
      font.family: root.fontFamily
      font.pixelSize: Style.font.bodySmall
      elide: Text.ElideRight
      anchors.left: parent.left
      anchors.leftMargin: Style.space(8)
      anchors.right: modelTokens.left
      anchors.rightMargin: Style.space(8)
      anchors.verticalCenter: parent.verticalCenter
    }

    Text {
      id: modelTokens
      textFormat: Text.PlainText
      text: modelRow.row ? usage.formatTokenCount(modelRow.row.total) : ""
      color: root.dim
      font.family: root.fontFamily
      font.pixelSize: Style.font.bodySmall
      font.bold: true
      anchors.right: parent.right
      anchors.rightMargin: Style.space(8)
      anchors.verticalCenter: parent.verticalCenter
    }

    MouseArea {
      id: modelHover
      anchors.fill: parent
      hoverEnabled: true
      acceptedButtons: Qt.NoButton
    }

    PanelToolTip {
      visible: modelHover.containsMouse
      text: root.modelTooltip(modelRow.row)
      fontFamily: root.fontFamily
    }
  }
}
