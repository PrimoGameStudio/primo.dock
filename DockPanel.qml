import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import Quickshell.Wayland
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "DockModel.js" as DockModel
import "IconResolver.js" as IconResolver

Item {
    id: root

    // Properties injected by Omarchy Shell host
    property string omarchyPath: Quickshell.env("OMARCHY_PATH")
    property var shell: null
    property var manifest: null
    property var pluginRegistry: null

    // File type and size bounds for descriptor-validated reads (guard against DoS / binary injection)
    readonly property int maxShellJsonSize: 65536
    readonly property int maxDockSettingsSize: 65536
    readonly property int maxBarOffSize: 1024
    function isSafeText(t, max) {
        if (t == null) return false
        var s = String(t)
        if (s.length > max) return false
        if (s.indexOf("\u0000") !== -1) return false
        return true
    }
    // Strict integer 4..64 validation for cava bars — data, not shell source (Option 1)
    function validatedVisualizerBars() {
        var raw = dockSettings ? dockSettings.visualizerBars : 32
        var n = Math.floor(Number(raw))
        if (!isFinite(n)) return 32
        if (n < 4) return 4
        if (n > 64) return 64
        return n
    }
    readonly property int safeVisualizerBars: validatedVisualizerBars()
    readonly property string pluginDir: Quickshell.env("HOME") + "/.config/omarchy/plugins/primo.dock"
    readonly property string safeReadHelper: pluginDir + "/helpers/safeRead.py"
    readonly property string settingsWriterHelper: pluginDir + "/helpers/settingsWriter.py"
    readonly property string dockLogHelper: pluginDir + "/helpers/dockLog.py"
    readonly property string cavaHelper: pluginDir + "/helpers/cava-gen.py"
    readonly property string debugLogPath: Quickshell.env("HOME") + "/.local/state/omarchy/primo.dock/debug.log"
    // Strict opt-in: debug logging defaults OFF (unlike the !== false features above)
    readonly property bool dockDebugLogging: dockSettings.debugLogging === true

    // Dock state & Multi-source Live Bar Position Tracking
    property bool opened: true
    property bool pluginEnabled: true
    property string shellConfigPath: Quickshell.env("HOME") + "/.config/omarchy/shell.json"
    property string detectedBarPosition: "top"

    // Live bar position (where the Omarchy bar sits)
    property string barPosition: {
        if (shell && shell.bar && shell.bar.position) return shell.bar.position
        if (shell && shell.barConfig && shell.barConfig.position) return shell.barConfig.position
        return detectedBarPosition
    }
    // Dock edge: manual placement, or "auto" = opposite side from the bar
    readonly property string dockSide: {
        var p = root.dockPlacement
        if (p === "top" || p === "bottom" || p === "left" || p === "right") return p
        if (barPosition === "top") return "bottom"
        if (barPosition === "bottom") return "top"
        if (barPosition === "left") return "right"
        if (barPosition === "right") return "left"
        return "bottom"
    }
    // True when the dock shares an edge with the bar (manual placement onto the bar's edge)
    readonly property bool dockOverlapsBar: root.dockSide === root.barPosition
    // True only when the dock sits strictly opposite the bar — the one geometry
    // where its screen reservation cannot collide with the bar's. Same-edge and
    // adjacent-edge placements must not reserve, or the bar gets shortened/shoved.
    readonly property bool dockClearsBar: {
        if (root.dockSide === "top") return root.barPosition === "bottom"
        if (root.dockSide === "bottom") return root.barPosition === "top"
        if (root.dockSide === "left") return root.barPosition === "right"
        return root.barPosition === "left"
    }
    // Inward nudge when the dock shares the bar's edge (dropped when the bar hides)
    readonly property int dockEdgeNudge: (root.dockOverlapsBar && !root.barHidden) ? root.dockBarPadding : 0
    // Signed floating-window clearance away from the dock edge.
    // Magnitude matches the legacy ITEM_SIZE/2 shift exactly (bash truncates, hence floor).
    readonly property int dockFloatOffsetX: {
        var c = Math.floor(root.dockItemSize / 2)
        if (root.dockSide === "left") return c
        if (root.dockSide === "right") return -c
        return 0
    }
    readonly property int dockFloatOffsetY: {
        var c = Math.floor(root.dockItemSize / 2)
        if (root.dockSide === "top") return c
        if (root.dockSide === "bottom") return -c
        return 0
    }
    // When true, the dock-edge clearance above only shifts windows floating
    // on the display that hosts the dock; windows on other displays center
    // exactly. The dock screen name is compared inside the float scripts.
    readonly property bool dockFloatOffsetPrimaryOnly: dockSettings.floatOffsetPrimaryOnly !== false
    readonly property string dockScreenName: (root.targetScreen && root.targetScreen.name) ? String(root.targetScreen.name) : ""
    // Edge gap: base gap plus barPadding nudge when sharing the bar's edge
    readonly property int dockEdgeGap: (Style.gapsOut || 5) + root.dockEdgeNudge
    readonly property bool isVertical: dockSide === "left" || dockSide === "right"

    // Direct IPC handler for primo.dock target
    IpcHandler {
        target: "primo.dock"
        function open() { root.open(""); return "ok" }
        function close() { root.close(); return "ok" }
        function toggle() { root.toggle(); return "ok" }
        function refresh() { return root.refresh() }
        function debug(state: string) { return root.setDebugLogging(state) }
        function minimizeFocused() { return root.minimizeFocused() }
        function restoreMinimized() { return root.restoreMinimized() }
    }

    // Debug logging: file append via dockLog.py when dockDebugLogging is on.
    // Fire-and-forget with drop-when-busy (debug events are rare lifecycle
    // points, never hot paths) — mirrors the refreshClients() guard.
    Process {
        id: logProc
    }

    function dbg(tag, msg) {
        if (!root.dockDebugLogging) return
        if (logProc.running) return
        logProc.command = ["python3", root.dockLogHelper, root.debugLogPath, String(tag), String(msg)]
        logProc.running = true
    }

    // Toggle debug logging now + persist to settings (IPC: debug on/off/toggle)
    function setDebugLogging(state) {
        var want = root.dockDebugLogging
        var arg = String(state == null ? "" : state).toLowerCase().trim()
        if (arg === "on" || arg === "1" || arg === "true") want = true
        else if (arg === "off" || arg === "0" || arg === "false") want = false
        else want = !want
        var next = JSON.parse(JSON.stringify(root.dockSettings))
        next.debugLogging = want
        root.dockSettings = next
        root.saveSettings()
        // Log via console either way (the file writer only runs when enabled,
        // and this call may have just disabled it)
        console.log("primo.dock: debug logging " + (want ? "on (" + root.debugLogPath + ")" : "off"))
        if (want) root.dbg("debug", "logging enabled")
        return want ? "ok on" : "ok off"
    }

    // Methods called by shell.summon / shell.hide / shell.toggle
    function open(payloadJson) {
        root.opened = true
    }

    function close() {
        root.opened = false
        root.activeMenuItem = null
        root.activeSystemItem = null
    }

    function toggle() {
        root.opened = !root.opened
        root.activeMenuItem = null
        root.activeSystemItem = null
    }

    // Standalone plugin lifecycle: enabled by default, disabled ONLY if in disabledPlugins
    function updatePluginEnabled() {
        root.pluginEnabled = true
    }

    // Bounded no-follow descriptor-validated read for shell.json (data path, not FileView text source)
    Process {
        id: shellSafeRead
        command: ["python3", root.safeReadHelper, root.shellConfigPath, String(root.maxShellJsonSize)]
        stdout: StdioCollector {
            waitForEnd: true
            onStreamFinished: {
                var doc = text
                if (!root.isSafeText(doc, root.maxShellJsonSize)) return
                root.updatePluginEnabled()
                try {
                    var cfg = JSON.parse(doc)
                    if (cfg && cfg.bar && cfg.bar.position) {
                        root.detectedBarPosition = cfg.bar.position
                    }
                } catch(e) {}
                root.refreshLayers()
            }
        }
    }

    Timer {
        id: shellConfigDebounce
        interval: 150
        repeat: false
        onTriggered: {
            if (!shellSafeRead.running) shellSafeRead.running = true
        }
    }

    // Coalesce rapid toplevel/workspace/monitor/library bursts into one rebuild
    Timer {
        id: dockItemsDebounce
        interval: 120
        repeat: false
        onTriggered: root.updateDockItems()
    }

    function requestDockItemsUpdate() {
        dockItemsDebounce.restart()
    }

    Timer {
        id: shellPollTimer
        interval: 3000
        repeat: true
        running: true
        onTriggered: {
            if (!shellSafeRead.running) shellSafeRead.running = true
        }
    }

    Connections {
        target: root.pluginRegistry ? root.pluginRegistry : (shell ? shell.pluginRegistry : null)
        ignoreUnknownSignals: true
        function onPluginsChanged() { root.updatePluginEnabled() }
    }

    // Safe compositor unmap-remap sequence on orientation shift or monitor standby/wake
    property bool forceRemap: false

    readonly property var targetScreen: {
        var mon = root.dockSettings.monitor
        var screens = Quickshell.screens || []
        if (!mon || mon === "primary") return screens.length > 0 ? screens[0] : null
        for (var i = 0; i < screens.length; i++) {
            if (screens[i].name === mon) return screens[i]
        }
        return screens.length > 0 ? screens[0] : null
    }

    readonly property var screenModel: {
        var mon = root.dockSettings.monitor
        var screens = Quickshell.screens || []
        if (mon === "all") return screens
        var s = root.targetScreen
        return s ? [s] : []
    }

    Connections {
        target: Quickshell
        function onScreensChanged() {
            root.forceRemap = true
            remapTimer.restart()
        }
    }

    Process {
        id: monitorSocketProc
        running: true
        command: ["bash", "-c", "socat - UNIX-CONNECT:$XDG_RUNTIME_DIR/hyprland/$HYPRLAND_INSTANCE_SIGNATURE/.socket2.sock 2>/dev/null || sleep infinity"]
        stdout: SplitParser {
            onRead: function(line) {
                var text = String(line).trim()
                if (text.indexOf("monitoradded") === 0 || text.indexOf("monitorremoved") === 0 || text.indexOf("dpms") === 0) {
                    root.forceRemap = true
                    remapTimer.restart()
                    root.refreshLayers()
                }
            }
        }
    }

    Timer {
        id: remapTimer
        interval: 150
        repeat: false
        onTriggered: {
            root.forceRemap = false
        }
    }

    onBarPositionChanged: {
        root.forceRemap = true
        remapTimer.restart()
    }

    // Periodic sync timer for guaranteed real-time layer alignment
    Timer {
        id: syncPollTimer
        interval: 1000
        repeat: true
        running: true
        onTriggered: {
            root.refreshLayers()
        }
    }

    // Real-time Bar Position detection via Hyprland layer shell
    Process {
        id: layersProc
        running: true
        command: ["hyprctl", "layers", "-j"]
        stdout: StdioCollector {
            waitForEnd: true
            onStreamFinished: {
                try {
                    var data = JSON.parse(text)
                    for (var mon in data) {
                        var levels = data[mon].levels || {}
                        for (var lvl in levels) {
                            var layers = levels[lvl] || []
                            for (var i = 0; i < layers.length; i++) {
                                var l = layers[i]
                                if (l.namespace === "omarchy-bar") {
                                    var newPos = (l.w < l.h) ? (l.x === 0 ? "left" : "right") : (l.y === 0 ? "top" : "bottom")
                                    if (root.detectedBarPosition !== newPos) {
                                        root.detectedBarPosition = newPos
                                    }
                                    return
                                }
                            }
                        }
                    }
                } catch(e) {}
            }
        }
    }

    function refreshLayers() {
        if (!layersProc.running) layersProc.running = true
    }

    // Dynamic system tiling border size & rounding
    property int systemBorderSize: 2
    property int systemRounding: Style.cornerRadius >= 0 ? Style.cornerRadius : 12

    // Single Active Right-Click Menu State & Precise Target Index
    property var activeMenuItem: null
    property int activeMenuItemIndex: 0
    readonly property bool isMenuOpen: activeMenuItem !== null

    // Desktop-file quick actions ([Desktop Action] sections) for the open app menu
    readonly property int maxMenuActions: 6
    property var activeMenuEntry: null
    property var activeMenuActions: []
    readonly property int menuActionRows: Math.min(root.activeMenuActions.length, root.maxMenuActions)

    // Single predicate for "this desktop action duplicates Open New Window"
    function isNewWindowAction(a) {
        if (!a) return false
        var idKey = String(a.id || "").toLowerCase().replace(/[-_.]/g, "")
        var nm = String(a.name || "").toLowerCase()
        return idKey.indexOf("newwindow") >= 0 || nm.indexOf("new window") === 0
    }

    // Index of the desktop action that duplicates "Open New Window" (merged into the ＋ row), else -1
    readonly property int newWindowActionIndex: {
        for (var i = 0; i < root.menuActionRows; i++) {
            if (root.isNewWindowAction(root.activeMenuActions[i])) return i
        }
        return -1
    }
    readonly property bool hasMergedNewWindowAction: root.newWindowActionIndex >= 0

    // "Windows" group (header + list) only appears once an app has two-plus windows
    readonly property bool showWindowList: !!root.activeMenuItem && root.activeMenuItem.isRunning === true
        && Number(root.activeMenuItem.windowCount) >= 2

    // Actions shown under the "Actions" header (excludes the merged new-window action)
    readonly property var listedMenuActions: {
        var acts = []
        for (var i = 0; i < root.menuActionRows; i++) {
            if (root.hasMergedNewWindowAction && i === root.newWindowActionIndex) continue
            acts.push(root.activeMenuActions[i])
        }
        return acts
    }

    // Resolve the .desktop entry + its actions whenever the app menu opens/closes
    onActiveMenuItemChanged: {
        if (!root.activeMenuItem) {
            root.activeMenuEntry = null
            root.activeMenuActions = []
            return
        }
        root.activeMenuEntry = root.resolveDesktopEntry(root.activeMenuItem)
        var de = root.activeMenuEntry
        root.activeMenuActions = (de && de.actions && de.actions.length > 0) ? de.actions : []
    }

    function resolveDesktopEntry(item) {
        try {
            var id = String((item && item.appId) || "")
            var de = id.length > 0 ? DesktopEntries.byId(id) : null
            if (!de && id.length > 0) de = DesktopEntries.heuristicLookup(id)
            var cls = String((item && item.appClass) || "")
            if (!de && cls.length > 0) de = DesktopEntries.heuristicLookup(cls)
            return (de && de.isValid && de.isValid()) ? de : (de || null)
        } catch (e) {
            return null
        }
    }

    // Launch a [Desktop Action] command under uwsm like every other launcher here.
    // entry: the DesktopEntry the action belongs to (for workingDirectory); when
    // omitted, falls back to the open app menu's resolved entry.
    function launchDesktopAction(action, entry) {
        if (!action || !action.command || action.command.length === 0) return
        var src = (entry !== undefined) ? entry : root.activeMenuEntry
        var cmd = ["uwsm-app", "--"]
        for (var i = 0; i < action.command.length; i++) cmd.push(String(action.command[i]))
        if (src && src.workingDirectory && String(src.workingDirectory).length > 0) {
            Quickshell.execDetached({ command: cmd, workingDirectory: String(src.workingDirectory) })
        } else {
            Quickshell.execDetached({ command: cmd })
        }
    }

    // Shared polling budgets for the detached float scripts below. The outer
    // appearance watch waits for app-launch latency (seconds are legitimate);
    // the confirm loops wait for compositor state-flip ack (ms when fast, so
    // a ~2s budget keeps loaded systems covered). Fast paths break on first
    // success, so the larger budget adds no success-path latency.
    readonly property int floatWatchTries: 60
    readonly property real floatWatchSleep: 0.1
    readonly property int floatConfirmTries: 20
    readonly property real floatConfirmSleep: 0.1

    // Common env prefix for the float scripts: gated debug self-report on
    // timeout via dockLog.py (DBG=1 only when debug logging is on).
    function floatScriptEnv() {
        return "DBG=" + (root.dockDebugLogging ? "1" : "0") + "; LOG=" + Util.shellQuote(root.debugLogPath) + "; HELPER=" + Util.shellQuote(root.dockLogHelper) + "; "
    }
    // Gated timeout report; label may reference bash vars ($ADDR/$CLS) which
    // expand inside the double quotes. Ends with exit 1 (execDetached ignores
    // it today, but it is honest and future-proof).
    function floatTimeoutReport(label) {
        return "[ \"$DBG\" = \"1\" ] && python3 \"$HELPER\" \"$LOG\" float \"" + label + "\" 2>/dev/null; exit 1"
    }
    // Shared float-state confirm poll. Mode "true" waits for floating==true
    // (fresh launches, resize); mode "flip" waits for any change from the
    // BEFORE_FLOAT baseline (toggle either direction).
    function floatConfirmSnippet(mode) {
        var cond = (mode === "flip") ? "[ \"$FLOAT\" != \"$BEFORE_FLOAT\" ]" : "[ \"$FLOAT\" = \"true\" ]"
        return "for _ in $(seq 1 " + root.floatConfirmTries + "); do FLOAT=$(hyprctl clients -j | jq -r --arg a \"$ADDR\" '.[] | select(.address==$a) | .floating'); if " + cond + "; then break; fi; sleep " + root.floatConfirmSleep + "; done; "
    }
    // Shared env prefix for the float scripts: resize ratios, dock-edge
    // clearance offsets, and the dock-screen gate. Expects callers to have
    // already set their identity var (CLS= or ADDR=) before/after this.
    function floatEnvPrefix(ratioX, ratioY) {
        return "RATIO_X=" + Util.shellQuote(String(ratioX)) + "; RATIO_Y=" + Util.shellQuote(String(ratioY)) + "; OFF_X=" + Util.shellQuote(String(root.dockFloatOffsetX)) + "; OFF_Y=" + Util.shellQuote(String(root.dockFloatOffsetY)) + "; PRIMARY_MON=" + Util.shellQuote(root.dockScreenName) + "; OFFSET_ONLY=" + (root.dockFloatOffsetPrimaryOnly ? "1" : "0") + "; "
    }
    // Shared monitor-geometry + center/resize fragment. Operates on $ADDR
    // (already confirmed floating by the caller) with $RATIO_X/$RATIO_Y and
    // the offset vars from floatEnvPrefix. Resolves the window's monitor,
    // falls back to the focused monitor, defaults SCALE to 1, exits 0 when
    // geometry is unavailable (Option A), then resizes to the configured
    // ratios and centers on the monitor (global layout coordinates).
    function floatCenterOnMonitorSnippet() {
        return "MON=$(hyprctl clients -j | jq -r --arg a \"$ADDR\" '.[] | select(.address==$a) | .monitor'); "
            + "MON_NAME=$(hyprctl monitors -j | jq -r --arg m \"$MON\" '.[] | select(.id==($m|tonumber)) | .name'); "
            + "if [ \"$OFFSET_ONLY\" = \"1\" ] && [ -n \"$MON_NAME\" ] && [ -n \"$PRIMARY_MON\" ] && [ \"$MON_NAME\" != \"$PRIMARY_MON\" ]; then OX=0; OY=0; else OX=$OFF_X; OY=$OFF_Y; fi; "
            + "MW=$(hyprctl monitors -j | jq -r --arg m \"$MON\" '.[] | select(.id==($m|tonumber)) | .width'); MH=$(hyprctl monitors -j | jq -r --arg m \"$MON\" '.[] | select(.id==($m|tonumber)) | .height'); MX=$(hyprctl monitors -j | jq -r --arg m \"$MON\" '.[] | select(.id==($m|tonumber)) | .x'); MY=$(hyprctl monitors -j | jq -r --arg m \"$MON\" '.[] | select(.id==($m|tonumber)) | .y'); SCALE=$(hyprctl monitors -j | jq -r --arg m \"$MON\" '.[] | select(.id==($m|tonumber)) | .scale'); "
            + "if [ -z \"$MW\" ] || [ \"$MW\" = \"null\" ] || [ -z \"$MH\" ] || [ \"$MH\" = \"null\" ]; then MW=$(hyprctl monitors -j | jq -r '.[] | select(.focused==true) | .width'); MH=$(hyprctl monitors -j | jq -r '.[] | select(.focused==true) | .height'); MX=$(hyprctl monitors -j | jq -r '.[] | select(.focused==true) | .x'); MY=$(hyprctl monitors -j | jq -r '.[] | select(.focused==true) | .y'); SCALE=$(hyprctl monitors -j | jq -r '.[] | select(.focused==true) | .scale'); fi; "
            + "if [ -z \"$SCALE\" ] || [ \"$SCALE\" = \"null\" ]; then SCALE=1; fi; "
            + "if [ -z \"$MW\" ] || [ -z \"$MH\" ] || [ \"$MW\" = \"null\" ] || [ \"$MH\" = \"null\" ]; then exit 0; fi; "
            + "NW=$(awk -v mw=\"$MW\" -v s=\"$SCALE\" -v r=\"$RATIO_X\" 'BEGIN{printf \"%d\", mw/s*r}'); NH=$(awk -v mh=\"$MH\" -v s=\"$SCALE\" -v r=\"$RATIO_Y\" 'BEGIN{printf \"%d\", mh/s*r}'); MWL=$(awk -v mw=\"$MW\" -v s=\"$SCALE\" 'BEGIN{printf \"%d\", mw/s}'); MHL=$(awk -v mh=\"$MH\" -v s=\"$SCALE\" 'BEGIN{printf \"%d\", mh/s}'); "
            + "NX=$((MX + (MWL - NW)/2 + OX)); NY=$((MY + (MHL - NH)/2 + OY)); "
            + "hyprctl dispatch \"hl.dsp.window.resize({ window = \\\"address:$ADDR\\\", x = $NW, y = $NH })\" 2>/dev/null; "
            + "sleep 0.05; "
            + "hyprctl dispatch \"hl.dsp.window.move({ window = \\\"address:$ADDR\\\", x = $NX, y = $NY })\" 2>/dev/null; "
    }

    // Watch (≤6s) for the next NEW client of classHint and float + resize it.
    // Must be started BEFORE dispatching the launch so pre-existing windows
    // land in the baseline snapshot. Fresh Hyprland windows are tiled, so a
    // float toggle is deterministic; falls back to the core dispatcher.
    // After floating, the window is resized to floatingWindowScaleX/Y (default
    // 0.75 = 3/4 width + 3/4 height) and centered on its monitor (accounting
    // for monitor scale and global layout coordinates).
    function floatNextWindowOfClass(classHint) {
        var cls = String(classHint || "")
        if (!cls) return
        var ratioX = root.dockFloatingWindowScaleX
        var ratioY = root.dockFloatingWindowScaleY
        var script = root.floatScriptEnv() + "CLS=" + Util.shellQuote(cls) + "; " + root.floatEnvPrefix(ratioX, ratioY)
            + "BEFORE=$(hyprctl clients -j | jq -r '.[].address' | sort); "
            + "for i in $(seq 1 " + root.floatWatchTries + "); do "
            + "ADDR=$(hyprctl clients -j | jq -r --arg c \"$CLS\" '.[] | select(.class == $c) | .address' | sort | comm -13 <(printf '%s\\n' \"$BEFORE\") - | head -n1); "
            + "if [ -n \"$ADDR\" ]; then "
            + "hyprctl dispatch \"hl.dsp.window.float({ window = \\\"address:$ADDR\\\", action = \\\"toggle\\\" })\" 2>/dev/null; RC=$?; "
            + "[ $RC -ne 0 ] && { hyprctl dispatch \"togglefloating address:$ADDR\" 2>/dev/null; RC=$?; [ $RC -ne 0 ] && hyprctl dispatch \"togglefloating $ADDR\" 2>/dev/null; }; "
            + root.floatConfirmSnippet("true")
            + "if [ \"$FLOAT\" != \"true\" ]; then " + root.floatTimeoutReport("float confirm timed out for $ADDR (class $CLS)") + "; fi; "
            + root.floatCenterOnMonitorSnippet()
            + "exit 0; fi; "
            + "sleep " + root.floatWatchSleep + "; done; "
            + root.floatTimeoutReport("appearance watch timed out for class $CLS")
        Util.execDetached("bash -c " + Util.shellQuote(script))
    }

    // Resize a known floating window to floatingWindowScaleX/Y and center it.
    // Called after a successful tiled->floating toggle so existing windows
    // also obey the 3/4 monitor sizing (with monitor scale correction).
    function resizeFloatingWindow(addr) {
        var a = String(addr || "")
        if (!a) return
        var ratioX = root.dockFloatingWindowScaleX
        var ratioY = root.dockFloatingWindowScaleY
        var script = root.floatScriptEnv() + "ADDR=" + Util.shellQuote(a) + "; " + root.floatEnvPrefix(ratioX, ratioY)
            + root.floatConfirmSnippet("true")
            + "if [ \"$FLOAT\" != \"true\" ]; then " + root.floatTimeoutReport("float confirm timed out for $ADDR (resize)") + "; fi; "
            + root.floatCenterOnMonitorSnippet()
        Util.execDetached("bash -c " + Util.shellQuote(script))
    }

    // Toggle float/tile on a known window address. When toggling
    // tiled->floating, also resize to floatingWindowScale (default 0.75 =
    // 3/4) and center — shared by Super+click and the window-list pill.
    function toggleFloatForAddress(addr) {
        var a = String(addr || "")
        if (!a) return
        var ratioX = root.dockFloatingWindowScaleX
        var ratioY = root.dockFloatingWindowScaleY
        var script = root.floatScriptEnv() + "ADDR=" + Util.shellQuote(a) + "; " + root.floatEnvPrefix(ratioX, ratioY)
            + "BEFORE_FLOAT=$(hyprctl clients -j | jq -r --arg a \"$ADDR\" '.[] | select(.address==$a) | .floating'); "
            + "hyprctl dispatch \"hl.dsp.window.float({ window = \\\"address:$ADDR\\\", action = \\\"toggle\\\" })\" 2>/dev/null; RC=$?; "
            + "[ $RC -ne 0 ] && { hyprctl dispatch \"togglefloating address:$ADDR\" 2>/dev/null; RC=$?; [ $RC -ne 0 ] && hyprctl dispatch \"togglefloating $ADDR\" 2>/dev/null; }; "
            + root.floatConfirmSnippet("flip")
            + "if [ \"$FLOAT\" = \"$BEFORE_FLOAT\" ]; then " + root.floatTimeoutReport("float flip timed out for $ADDR") + "; fi; "
            + "if [ \"$FLOAT\" != \"true\" ]; then exit 0; fi; "
            + root.floatCenterOnMonitorSnippet()
        Util.execDetached("bash -c " + Util.shellQuote(script))
    }

    // Unified "Open New Window" semantics shared by middle-click and the ＋ row:
    // prefer the app's own [Desktop Action new-window] command when defined,
    // otherwise force a brand-new instance via the launchApp chain.
    // New windows open floating when openWindowMode is "floating"; a held
    // Super key inverts the default in either mode.
    readonly property bool dockOpenFloating: String(dockSettings.openWindowMode || "tiled") === "floating"
    function shouldFloatForLaunch(superHeld) {
        if (superHeld) return !root.dockOpenFloating
        return root.dockOpenFloating
    }
    function openNewWindowForItem(item, superHeld) {
        var de = root.resolveDesktopEntry(item)
        if (item && root.shouldFloatForLaunch(superHeld)) root.floatNextWindowOfClass(String(item.appId || ""))
        var acts = (de && de.actions) ? de.actions : []
        var cap = Math.min(acts.length, root.maxMenuActions)
        for (var i = 0; i < cap; i++) {
            if (root.isNewWindowAction(acts[i])) {
                root.launchDesktopAction(acts[i], de)
                return
            }
        }
        root.launchApp(item, true)
    }

    // Super+right-click / Super+long-press System menu state (mutually exclusive with app menu)
    property var activeSystemItem: null
    property int activeSystemItemIndex: 0
    readonly property bool isSystemMenuOpen: activeSystemItem !== null

    // Index of whichever action menu is currently open (used for icon-centered geometry)
    readonly property int menuPositioningIndex: root.isMenuOpen ? root.activeMenuItemIndex : root.activeSystemItemIndex

    // Blank Space Context Menu State
    property bool isDockMenuOpen: false

    // Exact geometric coordinate centering for the overlay menu — includes interior overflow offsets
    readonly property real calculatedMenuLeft: {
        var s = root.targetScreen
        var screenW = s ? s.width : 1920
        var dockW = root.isVertical ? root.dockWindowThickness : root.dockSurfaceLength
        var dockLeft = (screenW - dockW) / 2
        var iconCenterX = root.isVertical
            ? dockLeft + root.dockWindowThickness / 2 + root.dockSurfaceHorizontalOffset
            : dockLeft + (root.dockWindowLength - root.dockContentLength) / 2 + root.menuPositioningIndex * root.dockItemSize + (root.dockItemSize - 4) / 2 + root.dockSurfaceHorizontalOffset
        var menuW = 230
        var targetLeft = iconCenterX - menuW / 2
        return Math.round(Math.max(6, Math.min(screenW - menuW - 6, targetLeft)))
    }

    readonly property real calculatedMenuTop: {
        var s = root.targetScreen
        var screenH = s ? s.height : 1080
        var dockH = root.isVertical ? root.dockSurfaceLength : root.dockWindowThickness
        var dockTop = (screenH - dockH) / 2
        var iconCenterY = root.isVertical
            ? dockTop + (root.dockWindowLength - root.dockContentLength) / 2 + root.menuPositioningIndex * root.dockItemSize + (root.dockItemSize - 4) / 2 + root.dockSurfaceVerticalOffset
            : dockTop + root.dockWindowThickness / 2 + root.dockSurfaceVerticalOffset
        var menuH = root.isMenuOpen ? root.actionMenuHeight : root.systemMenuHeight
        var targetTop = iconCenterY - menuH / 2
        return Math.round(Math.max(6, Math.min(screenH - menuH - 6, targetTop)))
    }

    Process {
        id: borderSizeProc
        running: true
        command: ["hyprctl", "getoption", "general:border_size", "-j"]
        stdout: StdioCollector {
            waitForEnd: true
            onStreamFinished: {
                try {
                    var parsed = JSON.parse(text)
                    if (parsed && parsed.int !== undefined && parsed.int > 0) {
                        root.systemBorderSize = parsed.int
                    }
                } catch(e) {}
            }
        }
    }

    Process {
        id: roundingProc
        running: true
        command: ["hyprctl", "getoption", "decoration:rounding", "-j"]
        stdout: StdioCollector {
            waitForEnd: true
            onStreamFinished: {
                try {
                    var parsed = JSON.parse(text)
                    if (parsed && parsed.int !== undefined && parsed.int >= 0) {
                        root.systemRounding = parsed.int
                    }
                } catch(e) {}
            }
        }
    }

    function requestSettingsRead() {
        if (settingsWriter.running || root.writePending || settingsSafeRead.running) {
            root.pendingRead = true
            return
        }
        root.readSeq = root.writeSeq
        settingsSafeRead.running = true
    }

    function refresh() {
        root.requestSettingsRead()
        if (!shellSafeRead.running) shellSafeRead.running = true
        root.refreshLayers()
        root.updatePluginEnabled()
        root.updateDockItems()
        return "ok"
    }

    // Minimized window tracking (windows parked on the special:minimized workspace)
    // shares one `hyprctl clients -j` probe with Hyprland group tracking below:
    // a single hyprctl+jq pass emits one compact JSON record per client (group
    // data, class and workspace for every window, title only for minimized ones)
    // instead of two full dumps every second. jq -c escapes newlines/tabs inside
    // client-controlled titles and classes, so they can never forge extra rows.
    // On a non-zero exit or an invalid record prior state is kept and retried.
    property var minimizedIds: []
    property var minimizedAddrs: ({})
    property var minimizedClassTitles: ({})
    // Last known non-special workspace per window address (and per class for
    // snapshots with no address), so restores return windows to where they were
    // minimized from. Populated by clientsProbe and stamped at minimize time.
    property var minimizedOrigins: ({})
    property var classOrigins: ({})
    // Address of the last window minimized via minimizeFocused() over IPC,
    // so restoreMinimized() can bring it back to its origin workspace.
    property string lastMinimizedAddr: ""

    Process {
        id: clientsProbe
        property var pendingClasses: []
        property var pendingAddrs: []
        property var pendingClassTitles: []
        property var pendingGroups: ({})
        property var pendingOrigins: ({})
        property var pendingClassOrigins: ({})
        property var seenAddrs: ({})
        property var seenClasses: ({})
        // Set when any probe line is not a valid row. onExited discards the whole
        // batch so one malformed record can never partially update dock state.
        property bool invalid: false
        // Consecutive-failure tracking: a missing jq (exit 127) or a dead
        // compositor socket fails silently per-tick, so count up and degrade
        // to a slow retry instead of respawning a doomed pipeline every second.
        property int failCount: 0
        property bool degraded: false

        // Normalize to bare lowercase hex so probe addresses match snapshot
        // meta.address values. Anything else is rejected, never used as a key.
        function bareAddress(v) {
            var s = String(v == null ? "" : v).toLowerCase().replace(/^0x/, "")
            return /^[0-9a-f]+$/.test(s) ? s : ""
        }

        command: ["bash", "-c", "hyprctl clients -j | jq -c '.[] | ({address: .address, grouped: (if (.grouped | type) == \"array\" then .grouped else [] end), class: (.class // \"\"), min: (.workspace.name == \"special:minimized\"), workspace: {id: .workspace.id, name: .workspace.name}} + (if .workspace.name == \"special:minimized\" then {title: (.title // \"\")} else {} end))'"]
        stdout: SplitParser {
            onRead: function(line) {
                var value = String(line).trim()
                if (!value || value.length === 0) return
                var row = null
                try {
                    row = JSON.parse(value)
                } catch (e) {
                    clientsProbe.invalid = true
                    return
                }
                if (!row || typeof row !== "object" || Array.isArray(row)) {
                    clientsProbe.invalid = true
                    return
                }
                var addr = clientsProbe.bareAddress(row.address)
                if (!addr) {
                    clientsProbe.invalid = true
                    return
                }
                var cls = row.class === undefined ? "" : row.class
                if (typeof cls !== "string" || cls.length > 4096 || cls.indexOf("\u0000") !== -1) {
                    clientsProbe.invalid = true
                    return
                }
                clientsProbe.seenAddrs[addr] = true
                if (cls) clientsProbe.seenClasses[cls] = true

                // Group membership is compositor-owned, but still validated
                // before it becomes a key that merges unrelated dock items.
                var members = []
                var grouped = Array.isArray(row.grouped) ? row.grouped : []
                for (var mi = 0; mi < grouped.length; mi++) {
                    var m = clientsProbe.bareAddress(grouped[mi])
                    if (m && members.indexOf(m) === -1) members.push(m)
                }
                if (members.indexOf(addr) === -1) members.push(addr)
                members.sort()
                clientsProbe.pendingGroups[addr] = members.join(",")

                // Remember the last non-special workspace per window/class so a
                // later restore can return it to where it was minimized from.
                if (row.min !== true) {
                    var ws = row.workspace
                    var wsName = ws && typeof ws === "object" ? ws.name : ""
                    var wsNum = ws && typeof ws === "object" ? Number(ws.id) : NaN
                    if (wsName !== "special:minimized" && isFinite(wsNum) && wsNum > 0) {
                        var origin = Math.floor(wsNum)
                        clientsProbe.pendingOrigins[addr] = origin
                        if (cls) clientsProbe.pendingClassOrigins[cls] = origin
                    }
                } else {
                    // Minimized rows carry title as opaque data, never as a
                    // protocol delimiter. classTitleKey JSON-encodes the pair so
                    // a title containing the old unit separator cannot forge one.
                    if (typeof row.title !== "string" || row.title.length > 4096 ||
                        row.title.indexOf("\u0000") !== -1) {
                        clientsProbe.invalid = true
                        return
                    }
                    clientsProbe.pendingClasses.push(cls)
                    clientsProbe.pendingAddrs.push(addr)
                    clientsProbe.pendingClassTitles.push(DockModel.classTitleKey(cls, row.title))
                }
            }
        }
        onExited: function(exitCode, exitStatus) {
            var invalidBatch = clientsProbe.invalid
            if (exitCode !== 0 || invalidBatch) {
                var reason = invalidBatch ? "invalid row" : "exit " + exitCode
                clientsProbe.pendingClasses = []
                clientsProbe.pendingAddrs = []
                clientsProbe.pendingClassTitles = []
                clientsProbe.pendingGroups = ({})
                clientsProbe.pendingOrigins = ({})
                clientsProbe.pendingClassOrigins = ({})
                clientsProbe.seenAddrs = ({})
                clientsProbe.seenClasses = ({})
                clientsProbe.invalid = false
                clientsProbe.failCount++
                if (clientsProbe.failCount >= 5 && !clientsProbe.degraded) {
                    clientsProbe.degraded = true
                    var failMsg = "clientsProbe failing (" + reason + ", x" + clientsProbe.failCount + ") — minimized/group tracking paused, retrying slowly" + (invalidBatch ? "" : "; check that hyprctl and jq are installed")
                    console.warn("primo.dock: " + failMsg)
                    root.dbg("probe", failMsg)
                }
                return
            }
            clientsProbe.invalid = false
            clientsProbe.failCount = 0
            if (clientsProbe.degraded) {
                clientsProbe.degraded = false
                console.log("primo.dock: clientsProbe recovered")
                root.dbg("probe", "clientsProbe recovered")
            }
            var nextClasses = clientsProbe.pendingClasses.slice()
            var nextAddrsMap = {}
            for (var i = 0; i < clientsProbe.pendingAddrs.length; i++) {
                nextAddrsMap[clientsProbe.pendingAddrs[i]] = true
            }
            var nextCTMap = {}
            for (var j = 0; j < clientsProbe.pendingClassTitles.length; j++) {
                nextCTMap[clientsProbe.pendingClassTitles[j]] = true
            }
            var nextGroups = clientsProbe.pendingGroups
            // Keep origins only for addresses/classes still present in this probe,
            // then overlay the freshly observed non-special workspaces.
            var nextOrigins = {}
            for (var oa in root.minimizedOrigins) {
                if (clientsProbe.seenAddrs[oa]) nextOrigins[oa] = root.minimizedOrigins[oa]
            }
            for (var pa in clientsProbe.pendingOrigins) nextOrigins[pa] = clientsProbe.pendingOrigins[pa]
            var nextClassOrigins = {}
            for (var oc in root.classOrigins) {
                if (clientsProbe.seenClasses[oc]) nextClassOrigins[oc] = root.classOrigins[oc]
            }
            for (var pc in clientsProbe.pendingClassOrigins) nextClassOrigins[pc] = clientsProbe.pendingClassOrigins[pc]
            clientsProbe.pendingClasses = []
            clientsProbe.pendingAddrs = []
            clientsProbe.pendingClassTitles = []
            clientsProbe.pendingGroups = ({})
            clientsProbe.pendingOrigins = ({})
            clientsProbe.pendingClassOrigins = ({})
            clientsProbe.seenAddrs = ({})
            clientsProbe.seenClasses = ({})
            root.minimizedOrigins = nextOrigins
            root.classOrigins = nextClassOrigins
            if (!root.arraysEqual(root.minimizedIds, nextClasses)) {
                root.minimizedIds = nextClasses
            }
            if (JSON.stringify(root.minimizedAddrs) !== JSON.stringify(nextAddrsMap)) {
                root.minimizedAddrs = nextAddrsMap
            }
            if (JSON.stringify(root.minimizedClassTitles) !== JSON.stringify(nextCTMap)) {
                root.minimizedClassTitles = nextCTMap
            }
            if (JSON.stringify(root.groupMap) !== JSON.stringify(nextGroups)) {
                root.groupMap = nextGroups
            }
        }
    }

    function arraysEqual(a, b) {
        if (!Array.isArray(a) || !Array.isArray(b)) return a === b
        if (a.length !== b.length) return false
        var set = {}
        for (var i = 0; i < a.length; i++) set[a[i]] = true
        for (var j = 0; j < b.length; j++) if (!set[b[j]]) return false
        return true
    }

    function refreshClients() {
        if (clientsProbe.running) return
        clientsProbe.pendingClasses = []
        clientsProbe.pendingAddrs = []
        clientsProbe.pendingClassTitles = []
        clientsProbe.pendingGroups = ({})
        clientsProbe.pendingOrigins = ({})
        clientsProbe.pendingClassOrigins = ({})
        clientsProbe.seenAddrs = ({})
        clientsProbe.seenClasses = ({})
        clientsProbe.invalid = false
        clientsProbe.running = true
    }

    // Remember where a window lived before it was parked on special:minimized.
    // Stamped at minimize time as well as learned by the probe, so restores
    // work even before the next one-second probe tick.
    function recordMinimizeOrigin(addr, appClass, wsId) {
        var n = Number(wsId)
        if (!isFinite(n) || n <= 0) return
        var origin = Math.floor(n)
        var bare = clientsProbe.bareAddress(addr)
        if (bare) root.minimizedOrigins[bare] = origin
        var cls = String(appClass == null ? "" : appClass)
        if (cls) root.classOrigins[cls] = origin
    }

    // Origin workspace of a window (address first, class fallback), or the
    // focused workspace when nothing is known — e.g. a dock restart while the
    // window was already parked, or an externally minimized window never seen.
    function originWorkspace(addr, appClass) {
        var bare = clientsProbe.bareAddress(addr)
        var id = bare ? root.minimizedOrigins[bare] : undefined
        if (id === undefined || id === null) {
            var cls = String(appClass == null ? "" : appClass)
            if (cls) id = root.classOrigins[cls]
        }
        var n = Number(id)
        if (isFinite(n) && n > 0) return Math.floor(n)
        return (Hyprland.focusedWorkspace ? Hyprland.focusedWorkspace.id : 1)
    }

    onMinimizedIdsChanged: requestDockItemsUpdate()
    onMinimizedAddrsChanged: requestDockItemsUpdate()
    onMinimizedClassTitlesChanged: requestDockItemsUpdate()

    // Hyprland group tracking (windows joined via togglegroup).
    // Maps bare lowercase hex address -> canonical group key (sorted member
    // addresses joined); solo windows map to their own address. Fed by the
    // shared clientsProbe above; Quickshell exposes no group info itself.
    property var groupMap: ({})

    onGroupMapChanged: requestDockItemsUpdate()
    onDockCombineGroupsChanged: requestDockItemsUpdate()

    // All persistent state lives in primo.dock-settings.json (single file, reads via Process+safeRead.py/StdioCollector, writes via atomic settingsWriter)
    property var pinnedIds: []
    property var blacklistIds: []
    property var dockItems: []
    property var appRows: (shell && shell.appLibrary) ? shell.appLibrary.sortedEntries("") : []

    // Bar hidden state for "toggleWithBar"
    property bool barHidden: false

    Process {
        id: barHiddenProbe
        running: true
        command: ["bash", "-c", "[[ -f $HOME/.local/state/omarchy/toggles/bar-off ]] && echo yes || echo no"]
        stdout: SplitParser { onRead: function(line) { root.barHidden = String(line).trim() === "yes" } }
    }

    Timer {
        interval: 1000
        repeat: true
        running: true
        property int probeTick: 0
        onTriggered: {
            barHiddenProbe.running = true
            // While the clients probe is degraded, retry it only every ~10s
            // instead of respawning a failing pipeline each tick.
            probeTick++
            if (!clientsProbe.degraded || probeTick % 10 === 0) root.refreshClients()
            root.refreshTitlesIfDrifted()
        }
    }

    // Basic dock settings + pinned apps persistence (~/.config/omarchy/primo.dock-settings.json)
    property string settingsPath: Quickshell.env("HOME") + "/.config/omarchy/primo.dock-settings.json"
    property var dockSettings: DockModel.DEFAULT_SETTINGS

    // Guard against hot-reload racing a pending save (pin/unpin & reorder)
    property bool writePending: false
    property string pendingDockJson: ""
    property bool pendingRead: false
    property int writeSeq: 0
    property int readSeq: 0
    property string lastWrittenJson: ""

    readonly property int dockItemSize: Number(dockSettings.itemSize) || 80
    readonly property int dockIconSize: Number(dockSettings.iconSize) || 38
    readonly property int dockPadding: Number(dockSettings.padding) || 48
    readonly property real dockHoverScale: Number(dockSettings.hoverScale) || 2
    readonly property real dockDragScale: Number(dockSettings.dragScale) || 2
    readonly property real dockBackgroundOpacity: Number(dockSettings.backgroundOpacity) || 0.98
    readonly property bool dockShowRunningDots: dockSettings.showRunningDots !== false
    readonly property bool dockShowTooltips: dockSettings.showTooltips !== false
    readonly property int dockLongPressDuration: Number(dockSettings.longPressDuration) || 600
    readonly property bool dockToggleWithBar: dockSettings.toggleWithBar !== false
    readonly property bool dockCombineGroups: dockSettings.combineGroups !== false
    readonly property string dockHoverEffect: dockSettings.hoverEffect || "zoom"
    readonly property string dockPlacement: dockSettings.placement || "auto"
    readonly property int dockBarPadding: {
        var v = Number(dockSettings.barPadding)
        if (!isFinite(v)) return 48
        return Math.max(0, Math.min(256, Math.round(v)))
    }
    readonly property bool dockShowVisualizer: dockSettings.showVisualizer !== false
    readonly property int dockVisualizerBars: Number(dockSettings.visualizerBars) || 32
    readonly property real dockFloatingWindowScaleX: {
        var v = Number(dockSettings.floatingWindowScaleX)
        if (!isFinite(v)) return 0.75
        return Math.max(0.1, Math.min(1.0, v))
    }
    readonly property real dockFloatingWindowScaleY: {
        var v = Number(dockSettings.floatingWindowScaleY)
        if (!isFinite(v)) return 0.75
        return Math.max(0.1, Math.min(1.0, v))
    }

    // Omarchy theme tint for monochrome dock icons (resolved live from the
    // Commons.Color singleton so theme switches apply without a restart).
    readonly property string dockIconTintMode: DockModel.ICON_TINT_MODES.indexOf(dockSettings.iconTintMode) !== -1 ? dockSettings.iconTintMode : "auto"
    readonly property color dockIconTintColor: {
        var c = String(dockSettings.iconTintColor || "accent")
        if (c === "foreground") return Commons.Color.foreground
        if (c === "barText") return Commons.Color.bar.text
        return Commons.Color.accent
    }
    readonly property real dockIconTintStrength: {
        var v = Number(dockSettings.iconTintStrength)
        if (!isFinite(v)) return 1.0
        return Math.max(0, Math.min(1, v))
    }

    // Cava audio visualizer process & data array
    property var visualizerLevels: []

    Process {
        id: cavaProc
        // Bound to effective dock visibility so teardown/hide SIGTERMs the
        // wrapper (which forwards to cava, reaps it, unlinks its mkstemp
        // config). Destruction terminates it the same way; the child also
        // arms PDEATHSIG as a backstop against orphaned cava processes.
        running: root.pluginEnabled && root.dockShowVisualizer && root.opened && !root.forceRemap && (!root.dockToggleWithBar || !root.barHidden)
        // Strict integer validated via safeVisualizerBars (4..64) and passed as argv data to helper — no shell interpolation
        command: ["python3", root.cavaHelper, String(root.safeVisualizerBars)]
        stdout: SplitParser {
            onRead: function(line) {
                var text = String(line).trim()
                if (!text) return
                var parts = text.split(";")
                var nums = []
                for (var i = 0; i < parts.length; i++) {
                    var n = Number(parts[i])
                    if (!isNaN(n)) {
                        nums.push(n / 100.0)
                    }
                }
                if (nums.length > 0) {
                    root.visualizerLevels = nums
                }
            }
        }
    }

    // Currently hovered item tracking for tooltips
    property var hoveredItemData: null
    property int hoveredItemIndex: -1

    Timer {
        id: tooltipDelayTimer
        interval: Number(dockSettings.showTooltipsDelay) || 350
        repeat: false
        property var pendingData: null
        property int pendingIndex: -1
        onTriggered: {
            root.hoveredItemData = pendingData
            root.hoveredItemIndex = pendingIndex
        }
    }

    // Derived dock card geometry (itemSize slots + padding, 2px antialiasing buffer)
    readonly property real dockWindowThickness: dockItemSize + 2
    readonly property real dockSurfaceThickness: dockItemSize - 2
    readonly property real dockContentThickness: dockItemSize - 4
    readonly property real dockWindowLength: root.itemsCount * dockItemSize + dockPadding + 4
    readonly property real dockSurfaceLength: root.itemsCount * dockItemSize + dockPadding
    readonly property real dockContentLength: root.itemsCount * dockItemSize + dockPadding - 10

    // Drag tracking for dynamic length — bubbled up from DockItem isDragging
    property int draggedIndex: -1
    readonly property bool isDraggingAny: root.draggedIndex >= 0

    // Hover/drag overflow — icons scale outside the visual card without clipping.
    // Interior-only: extra transparent padding is on the desktop side, not the screen edge.
    readonly property real dockMaxScale: Math.max(root.dockHoverScale, root.dockDragScale)
    readonly property real dockOverflowInterior: Math.max(0, Math.ceil(root.dockIconSize * root.dockMaxScale - root.dockSurfaceThickness)) + 2
    readonly property real dockSideOverhang: Math.max(0, (root.dockIconSize * root.dockMaxScale - root.dockItemSize) / 2 + 2)
    // Only magnifying effects (zoom/bounce) and drag need extra window length —
    // lift/glow/pulse/none stay within their slots, so no pad (avoids phantom shifts).
    readonly property bool dockEffectMagnifies: root.dockHoverEffect === "zoom" || root.dockHoverEffect === "bounce"
    // Dynamic horizontal length: only when hover/drag is on the first or last icon does the
    // window need extra length beyond the card, otherwise neighbours overlap inside window.
    readonly property real dockDynamicLengthPad: {
        if (!root.dockEffectMagnifies && !root.isDraggingAny) return 0
        var idx = root.isDraggingAny ? root.draggedIndex : root.hoveredItemIndex
        if (idx < 0) return 0
        if (idx === 0 || idx === root.itemsCount - 1) return Math.ceil(root.dockSideOverhang)
        return 0
    }
    readonly property real dockWindowLengthEffective: root.dockWindowLength + root.dockDynamicLengthPad
    // Effective window thickness/length including interior overflow
    readonly property real dockWindowThicknessEffective: root.dockWindowThickness + root.dockOverflowInterior
    // Offsets for symmetric thickness padding and dynamic overhang
    readonly property real dockSurfaceVerticalOffset: {
        if (!root.isVertical) return 0
        if (root.dockDynamicLengthPad === 0) return 0
        var didx = root.isDraggingAny ? root.draggedIndex : root.hoveredItemIndex
        if (didx === 0) return root.dockSideOverhang / 2
        if (didx === root.itemsCount - 1) return -root.dockSideOverhang / 2
        return 0
    }
    readonly property real dockSurfaceHorizontalOffset: {
        if (root.isVertical) return 0
        if (root.dockDynamicLengthPad === 0) return 0
        var didx = root.isDraggingAny ? root.draggedIndex : root.hoveredItemIndex
        if (didx === 0) return root.dockSideOverhang / 2
        if (didx === root.itemsCount - 1) return -root.dockSideOverhang / 2
        return 0
    }

    // QML-side snapshot of Hyprland per-window data. Attached properties
    // (toplevel.HyprlandToplevel) only resolve inside import context —
    // DockModel.js (.pragma library) cannot read them, so we precompute here.
    property var toplevelInfos: []

    function computeToplevelInfos() {
        var tops = ToplevelManager.toplevels ? ToplevelManager.toplevels.values : []
        var infos = []
        for (var i = 0; i < tops.length; i++) {
            var t = tops[i]
            var ht = t ? t.HyprlandToplevel : null
            var addr = (ht && ht.address) ? String(ht.address) : ""
            if (addr.length > 0 && addr.indexOf("0x") !== 0) addr = "0x" + addr
            var ws = ht ? ht.workspace : null
            var mon = ht ? ht.monitor : null
            infos.push({
                toplevel: t,
                title: (t && t.title) ? String(t.title) : "",
                address: addr,
                workspaceId: (ws && ws.id !== undefined) ? ws.id : -1,
                workspaceName: (ws && ws.name) ? String(ws.name) : "",
                monitorName: (mon && mon.name) ? String(mon.name) : ""
            })
        }
        return infos
    }

    // Titles (and lazily-reported Hyprland fields) settle AFTER a window opens;
    // nothing else fires a rebuild when only they change, so poll for drift.
    function refreshTitlesIfDrifted() {
        if (!root.toplevelInfos || root.toplevelInfos.length === 0) return
        if (!root.toplevelInfosMatch(computeToplevelInfos(), root.toplevelInfos)) {
            root.requestDockItemsUpdate()
        }
    }

    function toplevelInfosMatch(a, b) {
        if (!Array.isArray(a) || !Array.isArray(b)) return false
        if (a.length !== b.length) return false
        for (var i = 0; i < a.length; i++) {
            var x = a[i] || {}
            var y = b[i] || {}
            if (x.toplevel !== y.toplevel) return false
            if (x.title !== y.title) return false
            if (x.address !== y.address) return false
            if (x.workspaceId !== y.workspaceId) return false
            if (x.workspaceName !== y.workspaceName) return false
            if (x.monitorName !== y.monitorName) return false
        }
        return true
    }

    function updateDockItems() {
        root.toplevelInfos = computeToplevelInfos()
        var toplevels = ToplevelManager.toplevels ? ToplevelManager.toplevels.values : []
        var active = ToplevelManager.activeToplevel
        var lib = shell ? shell.appLibrary : null
        var fws = Hyprland.focusedWorkspace ? Hyprland.focusedWorkspace.id : undefined
        var fmon = Hyprland.focusedMonitor ? Hyprland.focusedMonitor.name : ""
        root.dockItems = DockModel.buildDockItems(root.pinnedIds, root.blacklistIds, toplevels, active, root.appRows, lib, root.minimizedIds, fws, fmon, root.minimizedAddrs, root.minimizedClassTitles, root.toplevelInfos, root.groupMap, root.dockCombineGroups, IconResolver.allCustomIcons())
        rebindOpenMenusToFreshItems()
    }

    // Locate an open menu's target inside a freshly built dockItems array so the
    // open card tracks live data instead of a stale snapshot (frozen titles,
    // window counts, pill states). Matched by stable id, then appId.
    function findRebuiltItem(oldItem) {
        if (!oldItem) return null
        for (var i = 0; i < root.dockItems.length; i++) {
            if (root.dockItems[i] && root.dockItems[i].id === oldItem.id) return root.dockItems[i]
        }
        for (var j = 0; j < root.dockItems.length; j++) {
            if (root.dockItems[j] && root.dockItems[j].appId === oldItem.appId) return root.dockItems[j]
        }
        return null
    }

    function rebindOpenMenusToFreshItems() {
        if (root.activeMenuItem) {
            var next = findRebuiltItem(root.activeMenuItem)
            if (next !== root.activeMenuItem) {
                root.activeMenuItemIndex = root.dockItems.indexOf(next)
                // Retriggering onActiveMenuItemChanged also refreshes desktop-action data;
                // assigning null (app gone) closes the card via isMenuOpen
                root.activeMenuItem = next
            }
        }
        if (root.activeSystemItem) {
            var sysNext = findRebuiltItem(root.activeSystemItem)
            if (sysNext !== root.activeSystemItem) {
                root.activeSystemItemIndex = root.dockItems.indexOf(sysNext)
                root.activeSystemItem = sysNext
            }
        }
    }

    onPinnedIdsChanged: requestDockItemsUpdate()
    onBlacklistIdsChanged: requestDockItemsUpdate()
    onAppRowsChanged: requestDockItemsUpdate()
    onShellChanged: {
        root.appRows = (shell && shell.appLibrary) ? shell.appLibrary.sortedEntries("") : []
        root.requestDockItemsUpdate()
    }

    Connections {
        target: ToplevelManager.toplevels
        function onValuesChanged() { root.requestDockItemsUpdate() }
    }

    Connections {
        target: ToplevelManager
        function onActiveToplevelChanged() { root.requestDockItemsUpdate() }
    }

    Connections {
        target: Hyprland
        function onFocusedWorkspaceChanged() { root.requestDockItemsUpdate() }
        function onFocusedMonitorChanged() { root.requestDockItemsUpdate() }
    }

    Connections {
        target: shell ? shell.appLibrary : null
        enabled: target !== null
        function onAppsChanged() {
            root.appRows = shell.appLibrary.sortedEntries("")
            // Installed desktop files may have changed: heuristic hits cached
            // in IconResolver must not shadow newly added/renamed entries.
            IconResolver.clearCache()
            root.requestDockItemsUpdate()
        }
    }

    // Omarchy theme switches move icons: drop heuristic cache and rebuild
    // so appLibrary.iconSource()/Quickshell.iconPath() re-resolve. The
    // debris of one switch (accent + foreground + background + shellValues
    // reassignments) coalesces into a single rebuild via the debounce.
    Connections {
        target: Commons.Color
        function clearThemeIconCache() {
            IconResolver.clearCache()
            root.dbg("theme", "icon cache cleared on theme change")
            root.requestDockItemsUpdate()
        }
        function onAccentChanged() { clearThemeIconCache() }
        function onForegroundChanged() { clearThemeIconCache() }
        function onBackgroundChanged() { clearThemeIconCache() }
        function onShellValuesChanged() { clearThemeIconCache() }
    }

    // Pinned apps live inside primo.dock-settings.json under "pinned"
    // (data reads via bounded no-follow helper safeRead.py, writes via atomic settingsWriter)
    Process {
        id: settingsSafeRead
        command: ["python3", root.safeReadHelper, root.settingsPath, String(root.maxDockSettingsSize)]
        stdout: StdioCollector {
            waitForEnd: true
            onStreamFinished: {
                // Stale poll: ignore if a save was queued after this read
                // started (TOCTOU) or is still in-flight before os.replace.
                if (root.readSeq < root.writeSeq || settingsWriter.running || root.writePending) return
                var doc = text
                // Strip UTF-8 BOM if present (manual edits)
                if (doc.length > 0 && doc.charCodeAt(0) === 0xFEFF) doc = doc.slice(1)
                if (!root.isSafeText(doc, root.maxDockSettingsSize)) return
                // If we have just written and the file hasn't caught up yet
                // (e.g. poll fired before os.replace visible), discard stale
                // content that doesn't match our last written version.
                if (root.lastWrittenJson !== "" && doc.trim() !== root.lastWrittenJson.trim()) {
                    // Only treat as stale if we are still within the write
                    // debounce window or file is older than our last write.
                    // If file genuinely differs (external edit) we will pick it
                    // up on next poll after debounce.
                    if (settingsWriter.running || root.writePending || root.readSeq < root.writeSeq) return
                    // Poll after ~3s with old content: check if our last write
                    // pinned list is not reflected in file -> stale
                    try {
                        var filePinned = DockModel.parsePinned(doc)
                        var memPinned = root.pinnedIds
                        if (JSON.stringify(filePinned) !== JSON.stringify(memPinned)) {
                            // File lags behind our in-memory state -> ignore
                            // and re-queue a fresh read after debounce.
                            root.pendingRead = true
                            verifyDebounce.restart()
                            return
                        }
                    } catch(e) {}
                }
                root.dockSettings = DockModel.parseSettings(doc)
                root.pinnedIds = DockModel.parsePinned(doc)
                root.blacklistIds = DockModel.parseBlacklist(doc)
                IconResolver.loadCustomIcons(root.extractCustomIcons(doc))
                root.updateDockItems()
            }
        }
    }

    Process {
        id: settingsWriter
        command: ["python3", root.settingsWriterHelper, root.settingsPath, ""]
        onExited: function(code, status) {
            // Drain coalesced saves before re-reading: prevents lost updates
            // when pin/unpin or reorder are fired faster than the writer.
            if (root.writePending) {
                var nextJson = root.pendingDockJson
                root.pendingDockJson = ""
                root.writePending = false
                settingsWriter.command = ["python3", root.settingsWriterHelper,
                          root.settingsPath, Qt.btoa(nextJson)]
                settingsWriter.running = true
                return
            }
            if (code === 0) {
                // Defer verification read so a pin/reorder that races the
                // writer's exit doesn't get reverted by stale content.
                verifyDebounce.restart()
                if (root.pendingRead) {
                    // pendingRead will be drained by the debounce timer
                }
            } else {
                // On failure, still drain a pending read if queued
                root.dbg("settings", "settingsWriter failed (exit " + code + ")")
                if (root.pendingRead) verifyDebounce.restart()
            }
        }
    }

    Timer {
        id: verifyDebounce
        interval: 180
        repeat: false
        onTriggered: {
            if (settingsWriter.running || root.writePending) {
                // Writer became busy again, wait for next exit
                return
            }
            if (root.pendingRead) root.pendingRead = false
            root.requestSettingsRead()
        }
    }

    Timer {
        id: settingsPollTimer
        interval: 3000
        repeat: true
        running: true
        onTriggered: {
            root.requestSettingsRead()
        }
    }

    function saveCustomIcons() {
        root.saveDockState()
    }

    // Single atomic write covering settings, pinned, blacklist and icon overrides
    function saveDockState() {
        var doc = {}
        try { doc = JSON.parse(DockModel.serializeSettings(root.dockSettings)) } catch (e) {}
        doc.pinned = JSON.parse(DockModel.serializePinned(root.pinnedIds)).pinned
        doc.blacklist = JSON.parse(DockModel.serializeBlacklist(root.blacklistIds)).blacklist
        doc.customIcons = IconResolver.allCustomIcons()
        var jsonStr = JSON.stringify(doc, null, 2) + "\n"
        root.lastWrittenJson = jsonStr
        root.writeSeq++
        // Coalesce if writer is busy: pin/unpin + reorder spam would
        // otherwise be dropped because Process.running ignores re-trigger
        // and a polling read would race the on-disk replace.
        if (settingsWriter.running || root.writePending) {
            root.pendingDockJson = jsonStr
            root.writePending = true
            return
        }
        settingsWriter.command = ["python3", root.settingsWriterHelper,
                  root.settingsPath, Qt.btoa(jsonStr)]
        settingsWriter.running = true
    }

    // Extract the flat appId→icon map from a merged state document
    function extractCustomIcons(docText) {
        try {
            var d = JSON.parse(docText || "{}")
            return (d && d.customIcons && typeof d.customIcons === "object") ? d.customIcons : {}
        } catch (e) {
            return {}
        }
    }

    // Kept as aliases: many call sites persist one section, but state is
    // stored in a single document
    function saveSettings() {
        root.saveDockState()
    }

    function savePinned() {
        root.saveDockState()
    }

    function setPinned(next) {
        root.pinnedIds = next
        root.savePinned()
        // Rebuild follows via onPinnedIdsChanged debounce; no direct call
        // (avoids a double rebuild per pin/unpin/reorder).
    }

    function saveBlacklist() {
        root.saveDockState()
    }

    function setBlacklist(next) {
        root.blacklistIds = next
        root.saveBlacklist()
        // Rebuild follows via onBlacklistIdsChanged debounce.
    }

    // Minimize an app to the dock (park all its windows on the special:minimized workspace)
    function minimizeItem(item) {
        if (!item || !item.appId) return
        var metas = (item.windows && item.windows.length) ? item.windows : []
        var dispatched = false
        for (var i = 0; i < metas.length; i++) {
            var addr = metas[i] ? metas[i].address : ""
            if (!addr) continue
            root.recordMinimizeOrigin(addr, metas[i].toplevel ? metas[i].toplevel.appId : "", metas[i].workspaceId)
            var lua = 'hl.dsp.window.move({ workspace = "special:minimized", follow = false, window = "address:' + addr + '" })'
            Util.execDetached("hyprctl dispatch " + Util.shellQuote(lua))
            dispatched = true
        }
        // No unsafe fallback: never generate Lua/shell source from the client-controlled app ID.
        // The exact address route above is the only path used for minimizing.
        root.refreshClients()
    }

    // Restore a minimized app to the workspace(s) it was minimized from and focus
    // one of its windows. Grouped/running items carry exact addresses: each member
    // goes back to its own origin (a group can span workspaces), then the last one
    // is focused. For min_<class> items there is no snapshot, so the app ID is
    // passed to jq as data via --arg and the remembered class origin is used.
    function restoreItem(item) {
        if (!item || !item.appId) return
        var wins = (item.windows && item.windows.length) ? item.windows : []
        var last = ""
        for (var i = 0; i < wins.length; i++) {
            var meta = wins[i]
            var addr = meta ? meta.address : ""
            if (!addr || (item.isGroup && !meta.isDocked)) continue
            var ws = root.originWorkspace(addr, meta.toplevel ? meta.toplevel.appId : item.appId)
            var lua = 'hl.dsp.window.move({ workspace = ' + Number(ws) + ', follow = false, window = "address:' + addr + '" })'
            Util.execDetached("hyprctl dispatch " + Util.shellQuote(lua))
            last = addr
        }
        if (last) {
            var focusWs = root.originWorkspace(last, item.appId)
            var focusLua = 'hl.dsp.window.move({ workspace = ' + Number(focusWs) + ', follow = true, window = "address:' + last + '" })'
            Util.execDetached("hyprctl dispatch " + Util.shellQuote(focusLua))
            root.refreshClients()
            return
        }
        var wsId = root.originWorkspace("", item.appId)
        var script = "ACTIVE=" + Number(wsId) + "; "
            + "ADDRS=$(hyprctl clients -j | jq -r --arg cls " + Util.shellQuote(item.appId)
            + " '.[] | select(.workspace.name == \"special:minimized\" and .class == $cls) | .address'); "
            + "last=\"\"; "
            + "for addr in $ADDRS; do "
            + "last=\"$addr\"; "
            + "hyprctl dispatch \"hl.dsp.window.move({ workspace = $ACTIVE, follow = false, window = \\\"address:$addr\\\" })\" >/dev/null 2>&1; "
            + "done; "
            + "if [ -n \"$last\" ]; then "
            + "hyprctl dispatch \"hl.dsp.window.move({ workspace = $ACTIVE, follow = true, window = \\\"address:$last\\\" })\" >/dev/null 2>&1; "
            + "fi"
        Util.execDetached("bash -c " + Util.shellQuote(script))
        root.refreshClients()
    }

    // Minimize the focused Hyprland window to the dock (special:minimized).
    // Called over IPC by the SUPER + M binding. Ignores the dock/shell itself.
    function minimizeFocused() {
        var active = ToplevelManager.activeToplevel
        if (!active) return "no active window"
        var ht = active.HyprlandToplevel
        if (!ht || !ht.address) return "no address"
        var appId = String(active.appId || "")
        if (appId === "quickshell" || appId === "hyprland") return "ignored"
        var addr = String(ht.address)
        if (addr.indexOf("0x") !== 0) addr = "0x" + addr
        root.recordMinimizeOrigin(addr, appId, ht.workspace ? ht.workspace.id : 0)
        var lua = 'hl.dsp.window.move({ workspace = "special:minimized", follow = false, window = "address:' + addr + '" })'
        Util.execDetached("hyprctl dispatch " + Util.shellQuote(lua))
        root.lastMinimizedAddr = addr
        root.refreshClients()
        return "ok"
    }

    // Restore the last window minimized via minimizeFocused() back to the
    // workspace it was minimized from and focus it. Called over IPC.
    function restoreMinimized() {
        var addr = root.lastMinimizedAddr
        if (!addr) return "none tracked"
        var wsId = root.originWorkspace(addr, "")
        var lua = 'hl.dsp.window.move({ workspace = ' + Number(wsId) + ', follow = true, window = "address:' + addr + '" })'
        Util.execDetached("hyprctl dispatch " + Util.shellQuote(lua))
        root.lastMinimizedAddr = ""
        root.refreshClients()
        return "ok"
    }

    // Launch a fresh instance of an app (used by middle-click and the action card)
    // Launch a Chromium --app webapp. appId and url are both client-derived
    // (the class/id comes from Hyprland, the URL is parsed from it). Rather
    // than funnel through omarchy-launch-or-focus-webapp -- whose host wrapper
    // flattens $@ into a string that omarchy-launch-or-focus then evals -- argv
    // is preserved all the way to the final launch: appId/url travel as
    // positional parameters, are never interpolated into the script source,
    // and nothing is evaled. forceNew always launches a fresh instance;
    // otherwise an existing window of the same class is focused first.
    function launchWebapp(appId, url, forceNew) {
        var launcher = root.omarchyPath + "/bin/omarchy-launch-webapp"
        if (forceNew) {
            Quickshell.execDetached(["bash", "-lc", "exec \"$@\"", "bash", launcher, url])
            return
        }
        // Focus-by-class: if a window of this class already exists, focus it;
        // otherwise fall through to the launch below. Untrusted data rides as
        // positional parameters ($1 = appId, then launcher, url), never
        // interpolated into the script source; no eval.
        var script =
            "ADDR=$(hyprctl clients -j | jq -r --arg cls \"$1\" '.[] | select(.class == $cls) | .address' | head -n1); " +
            "if [ -n \"$ADDR\" ]; then " +
            "  hyprctl dispatch \"hl.dsp.focus({ window = \\\"address:$ADDR\\\" })\" >/dev/null 2>&1; " +
            "else " +
            "  shift; exec \"$@\"; " +
            "fi"
        Quickshell.execDetached(["bash", "-lc", script, "bash", appId, launcher, url])
    }

    // Launch an app. forceNew=true (middle-click / "Open New Window") bypasses
    // focus-or-launch helpers so a genuinely new instance is requested.
    function launchApp(item, forceNew) {
        if (!item || !item.appId) return
        // Chromium --app ids (chrome-<host>__<path>-<profile>) usually have no
        // .desktop entry — relaunch via the URL the class encodes instead
        var appId = String(item.appId)
        if (!DesktopEntries.byId(appId) && DockModel.isWebappClassId(appId)) {
            var url = DockModel.webappUrlFromId(appId)
            if (url.length > 0) {
                launchWebapp(appId, url, forceNew)
                return
            }
        }
        // Known multi-instance-capable apps get their new-window flag injected.
        // The "--" terminator is required: gtk-launch's GOption parser rejects
        // unknown flags (exit before launch) unless they follow it.
        if (forceNew) {
            var flag = DockModel.newInstanceFlag(appId)
            if (flag) {
                Util.execDetached("uwsm-app -- gtk-launch " + Util.shellQuote(appId + ".desktop") + " -- " + Util.shellQuote(flag))
                return
            }
        }
        if (root.shell && root.shell.appLibrary && typeof root.shell.appLibrary.launch === "function") {
            root.shell.appLibrary.launch(item.appId, item.name)
            return
        }
        // Fail closed: only launch desktop entries that actually exist on the host.
        // item.exec is client-derived (raw Hyprland appId) and must never reach a shell.
        if (!DesktopEntries.byId(item.appId)) return
        Util.execDetached("uwsm-app -- gtk-launch " + Util.shellQuote(item.appId + ".desktop"))
    }

    // Close a single window (per-window ✕ / "Close Window" action)
    function closeWindow(meta) {
        if (!meta || !meta.toplevel) return
        if (meta.toplevel.close) meta.toplevel.close()
        root.activeMenuItem = null
    }

    // Toggle tile/float on a single window from the window list.
    // Operates on the snapshot address (same source as minimize/close);
    // address-less snapshots are a no-op. Closes the card like its
    // sibling pills.
    function toggleWindowFloat(meta) {
        if (!meta || !meta.address) return
        root.toggleFloatForAddress(String(meta.address))
        root.activeMenuItem = null
    }

    // Close every window of an app ("Close All Windows" action)
    function closeAllWindows(item) {
        if (!item || !item.toplevels) return
        for (var t = 0; t < item.toplevels.length; t++) {
            if (item.toplevels[t].close) item.toplevels[t].close()
        }
        root.activeMenuItem = null
    }

    // Active window of an app (falls back to the first listed window)
    function activeWindowOf(item) {
        if (!item || !item.windows) return null
        var wins = item.windows
        for (var i = 0; i < wins.length; i++) {
            if (wins[i].active) return wins[i]
        }
        return wins.length > 0 ? wins[0] : null
    }

    // Park a single window on the special:minimized workspace.
    // Snapshot addresses can be empty/stale (HyprlandToplevel association timing),
    // so fall back to resolving the window live via hyprctl (class + title match).
    function minimizeWindow(meta) {
        if (!meta || !meta.toplevel) return
        var cls = String(meta.toplevel.appId || "")
        root.recordMinimizeOrigin(meta.address, cls, meta.workspaceId)
        if (meta.address) {
            var lua = 'hl.dsp.window.move({ workspace = "special:minimized", follow = false, window = "address:' + meta.address + '" })'
            Util.execDetached("hyprctl dispatch " + Util.shellQuote(lua))
        } else {
            var ttl = String(meta.title || "")
            var script = "ADDR=$(hyprctl clients -j | jq -r --arg c " + Util.shellQuote(cls) + " --arg t " + Util.shellQuote(ttl)
                + " 'first(.[] | select(.class == $c and .title == $t and .workspace.name != \"special:minimized\") | .address) // empty' | head -n1); "
                + "[ -n \"$ADDR\" ] && hyprctl dispatch \"hl.dsp.window.move({ workspace = \\\"special:minimized\\\", follow = false, window = \\\"address:$ADDR\\\" })\""
            Util.execDetached("bash -c " + Util.shellQuote(script))
        }
        root.refreshClients()
        root.activeMenuItem = null
    }

    // Bring a single parked window back to the workspace it was minimized from
    function restoreWindow(meta) {
        if (!meta || !meta.toplevel) return
        var cls = String(meta.toplevel.appId || "")
        var wsId = root.originWorkspace(meta.address, cls)
        if (meta.address) {
            var lua = 'hl.dsp.window.move({ workspace = ' + Number(wsId) + ', follow = true, window = "address:' + meta.address + '" })'
            Util.execDetached("hyprctl dispatch " + Util.shellQuote(lua))
        } else {
            var ttl = String(meta.title || "")
            var script = "ADDR=$(hyprctl clients -j | jq -r --arg c " + Util.shellQuote(cls) + " --arg t " + Util.shellQuote(ttl)
                + " 'first(.[] | select(.class == $c and .title == $t and .workspace.name == \"special:minimized\") | .address) // empty' | head -n1); "
                + "[ -n \"$ADDR\" ] && hyprctl dispatch \"hl.dsp.window.move({ workspace = $ACTIVE, follow = true, window = \\\"address:$ADDR\\\" })\""
            var full = "ACTIVE=" + Number(wsId) + "; " + script
            Util.execDetached("bash -c " + Util.shellQuote(full))
        }
        root.refreshClients()
        root.activeMenuItem = null
    }

    // Activate a specific window from the window list.
    // Docked (special:minimized) windows must be restored off the hidden workspace —
    // a bare activate() would make Hyprland switch to that workspace instead.
    // isDocked is probe-derived; toplevel.minimized does NOT reflect special workspaces.
    function activateWindow(meta) {
        if (!meta || !meta.toplevel) return
        if (meta.isDocked) {
            root.restoreWindow(meta)
            return
        }
        if (meta.toplevel.activate) meta.toplevel.activate()
        root.activeMenuItem = null
    }

    // Scrollable window-list rows (capped at 8)
    readonly property int winListRows: {
        var item = root.activeMenuItem
        if (!item || !item.isRunning || !item.windows || !root.showWindowList) return 0
        return Math.min(8, item.windows.length)
    }

    // Total action-card height accounting for the window list (exact ColumnLayout fit)
    readonly property real actionMenuHeight: {
        var item = root.activeMenuItem
        var sum = 32 * 1 // new window
        var n = 1
        sum += 26 // "Actions" header (always shown above new window)
        n += 1
        if (item && item.isRunning) {
            sum += 32 // close window OR close all windows (mutually exclusive rows)
            n += 1
            sum += 32 // minimize
            n += 1
            if (root.showWindowList) {
                sum += 26 // "Windows" header
                n += 1
                sum += root.winListRows * 26 // window list
                n += 1
            }
        }
        if (root.listedMenuActions.length > 0) {
            sum += root.listedMenuActions.length * 32 // desktop-file action rows
            n += root.listedMenuActions.length
        }
        return sum + (n - 1) * 2 + 4
    }

    // System menu card height (two 32px rows + spacing + card padding)
    readonly property real systemMenuHeight: 32 * 2 + 2 + 4

    // One-shot check for external tools the dock shells out to (clientsProbe
    // and monitorSocketProc need hyprctl/jq/socat; float & minimize scripts
    // need jq too). Without this a missing tool fails silently per-tick.
    Process {
        id: depCheckProc
        stdout: SplitParser {
            onRead: function(line) {
                var value = String(line).trim()
                if (value.indexOf("MISSING:") === 0) {
                    var depMsg = "missing dependency: " + value.slice(8) + " — install it for full dock functionality"
                    console.warn("primo.dock: " + depMsg)
                    root.dbg("deps", depMsg)
                }
            }
        }
    }

    Component.onCompleted: {
        root.dockSettings = DockModel.parseSettings("")
        root.pinnedIds = DockModel.DEFAULT_PINNED.slice()
        root.blacklistIds = DockModel.DEFAULT_BLACKLIST.slice()
        IconResolver.loadCustomIcons({})
        depCheckProc.command = ["bash", "-c", "for t in hyprctl jq socat; do command -v \"$t\" >/dev/null 2>&1 || echo \"MISSING:$t\"; done"]
        depCheckProc.running = true
        refreshLayers()
        updatePluginEnabled()
        refreshClients()
        updateDockItems()
        // Kick descriptor-validated reads for authoritative state (data via argv/stdin, not FileView source)
        if (!shellSafeRead.running) shellSafeRead.running = true
        root.requestSettingsRead()
    }

    readonly property int itemsCount: Math.max(1, root.dockItems.length)

    // Outside-click dismissal for the action menu
    HyprlandFocusGrab {
        active: root.isMenuOpen || root.isDockMenuOpen || root.isSystemMenuOpen
        windows: [menuWindow, systemMenuWindow, dockMenuWindow, dockWindow]
        onCleared: {
            root.activeMenuItem = null
            root.activeSystemItem = null
            root.isDockMenuOpen = false
        }
    }

    // 1. The Main Solid Dock Window (Permanent, strictly 46px height/width, 100% jitter-free)
    PanelWindow {
        id: dockWindow
        screen: root.targetScreen
        visible: root.opened && root.pluginEnabled && !root.forceRemap

        WlrLayershell.namespace: "omarchy-dock"
        WlrLayershell.layer: WlrLayer.Top
        // OnDemand: clicking the dock grants keyboard focus so live modifier state
        // (e.g. Super held) is delivered before the button event — enables Super+click menus
        WlrLayershell.keyboardFocus: WlrKeyboardFocus.OnDemand
        exclusionMode: (root.opened && root.pluginEnabled && visible && (!root.dockToggleWithBar || !root.barHidden)) ? ExclusionMode.Auto : ExclusionMode.Ignore
        // Tight exclusive zone = visual card only (78px), interior overflow is transparent padding and must not push tiles.
        // Reserve only when strictly opposite the bar; same-edge or adjacent-edge
        // reservations are output-wide and shorten/shove the bar.
        WlrLayershell.exclusiveZone: (root.opened && root.pluginEnabled && visible && (!root.dockToggleWithBar || !root.barHidden) && root.dockClearsBar) ? Math.round(root.dockSurfaceThickness) : 0
        color: "transparent"

        anchors {
            top: root.dockSide === "top"
            bottom: root.dockSide === "bottom"
            left: root.dockSide === "left"
            right: root.dockSide === "right"
        }

        margins {
            bottom: (!root.isVertical && root.dockSide === "bottom") ? ((root.dockToggleWithBar && root.barHidden) ? -(root.dockWindowThicknessEffective + 10) : root.dockEdgeGap) : 0
            top: (!root.isVertical && root.dockSide === "top") ? ((root.dockToggleWithBar && root.barHidden) ? -(root.dockWindowThicknessEffective + 10) : root.dockEdgeGap) : 0
            right: (root.isVertical && root.dockSide === "right") ? ((root.dockToggleWithBar && root.barHidden) ? -(root.dockWindowThicknessEffective + 10) : root.dockEdgeGap) : 0
            left: (root.isVertical && root.dockSide === "left") ? ((root.dockToggleWithBar && root.barHidden) ? -(root.dockWindowThicknessEffective + 10) : root.dockEdgeGap) : 0
        }

        // Window includes interior overflow (transparent) + card; effective length expands dynamically at ends for side overhang
        implicitWidth: root.isVertical ? root.dockWindowThicknessEffective : root.dockWindowLengthEffective
        implicitHeight: root.isVertical ? root.dockWindowLengthEffective : root.dockWindowThicknessEffective

        Behavior on implicitWidth { NumberAnimation { duration: 120; easing.type: Easing.OutCubic } }
        Behavior on implicitHeight { NumberAnimation { duration: 120; easing.type: Easing.OutCubic } }

        // Main Visual Dock Card — anchored with offsets so overflow faces interior, card stays flush to screen edge
        Rectangle {
            id: dockSurface
            anchors.centerIn: parent
            anchors.verticalCenterOffset: root.dockSurfaceVerticalOffset
            anchors.horizontalCenterOffset: root.dockSurfaceHorizontalOffset
            clip: false
            Behavior on anchors.verticalCenterOffset { NumberAnimation { duration: 120; easing.type: Easing.OutCubic } }
            Behavior on anchors.horizontalCenterOffset { NumberAnimation { duration: 120; easing.type: Easing.OutCubic } }
            width: root.isVertical ? root.dockSurfaceThickness : root.dockSurfaceLength
            height: root.isVertical ? root.dockSurfaceLength : root.dockSurfaceThickness
            visible: root.opened && root.pluginEnabled && (!root.dockToggleWithBar || !root.barHidden) && !root.forceRemap

            color: Commons.Color.composed("bar.background", "bar.background-alpha", Commons.Color.background, root.dockBackgroundOpacity)
            border.width: root.systemBorderSize
            border.color: Commons.Color.accent
            radius: root.systemRounding
            antialiasing: true
            smooth: true

            Behavior on color { ColorAnimation { duration: 250 } }
            Behavior on border.color { ColorAnimation { duration: 250 } }
            Behavior on radius { NumberAnimation { duration: 250 } }

            // Blank space mouse area for right-click context menu
            // Long-press (touch-friendly) also opens the dock menu
            MouseArea {
                id: blankSpaceMouse
                anchors.fill: parent
                acceptedButtons: Qt.LeftButton | Qt.RightButton

                property bool suppressClick: false
                property real pressX: 0
                property real pressY: 0

                onPressed: function(mouse) {
                    suppressClick = false
                    if (mouse.button === Qt.LeftButton) {
                        pressX = mouse.x
                        pressY = mouse.y
                        blankLongPressTimer.restart()
                    } else {
                        blankLongPressTimer.stop()
                    }
                }

                onPositionChanged: function(mouse) {
                    // Finger moved — treat as a swipe/cancel, not a long press
                    var dx = mouse.x - pressX
                    var dy = mouse.y - pressY
                    if (dx * dx + dy * dy > 144) { // > 12px movement
                        blankLongPressTimer.stop()
                    }
                }

                onReleased: function(mouse) {
                    if (mouse.button === Qt.LeftButton) blankLongPressTimer.stop()
                }

                onClicked: function(mouse) {
                    if (suppressClick) return
                    if (mouse.button === Qt.RightButton) {
                        root.activeMenuItem = null
                        root.activeSystemItem = null
                        root.isDockMenuOpen = !root.isDockMenuOpen
                    } else {
                        root.activeMenuItem = null
                        root.activeSystemItem = null
                        root.isDockMenuOpen = false
                    }
                }

                Timer {
                    id: blankLongPressTimer
                    interval: root.dockLongPressDuration
                    repeat: false
                    onTriggered: {
                        blankSpaceMouse.suppressClick = true
                        root.activeMenuItem = null
                        root.activeSystemItem = null
                        root.isDockMenuOpen = !root.isDockMenuOpen
                    }
                }
            }

            // Audio Visualizer Backdrop
            Item {
                id: visualizerBackdrop
                anchors.fill: parent
                anchors.margins: root.systemBorderSize + 2
                z: 0
                visible: root.dockShowVisualizer

                Row {
                    visible: !root.isVertical
                    anchors.fill: parent
                    spacing: 2
                    opacity: 0.25

                    Repeater {
                        model: root.visualizerLevels
                        delegate: Rectangle {
                            required property var modelData
                            width: (parent.width - (root.visualizerLevels.length - 1) * 2) / root.visualizerLevels.length
                            height: parent.height * Math.max(0.05, modelData)
                            anchors.bottom: parent.bottom
                            color: Commons.Color.accent
                            radius: 2

                            Behavior on height {
                                NumberAnimation { duration: 50 }
                            }
                        }
                    }
                }

                Column {
                    visible: root.isVertical
                    anchors.fill: parent
                    spacing: 2
                    opacity: 0.25

                    Repeater {
                        model: root.visualizerLevels
                        delegate: Rectangle {
                            required property var modelData
                            height: (parent.height - (root.visualizerLevels.length - 1) * 2) / root.visualizerLevels.length
                            width: parent.width * Math.max(0.05, modelData)
                            // Per-side mirroring: grow inward from the screen edge
                            anchors.left: root.dockSide === "left" ? parent.left : undefined
                            anchors.right: root.dockSide === "right" ? parent.right : undefined
                            color: Commons.Color.accent
                            radius: 2

                            Behavior on width {
                                NumberAnimation { duration: 50 }
                            }
                        }
                    }
                }
            }

            Item {
                id: dockContent
                anchors.centerIn: parent
                clip: false
                width: root.isVertical ? root.dockContentThickness : root.dockContentLength
                height: root.isVertical ? root.dockContentLength : root.dockContentThickness
                z: 1

                MouseArea {
                    id: dockHoverOverlay
                    anchors.fill: parent
                    hoverEnabled: true
                    acceptedButtons: Qt.NoButton
                    z: 100

                    property real cursorCoord: root.isVertical ? mouseY : mouseX
                    property bool mouseInside: containsMouse

                    onPositionChanged: function(mouse) {
                        cursorCoord = root.isVertical ? mouse.y : mouse.x
                        if (!root.isDraggingAny && root.itemsCount > 0) {
                            var idx = Math.max(0, Math.min(root.itemsCount - 1, Math.round((cursorCoord - root.dockItemSize / 2) / root.dockItemSize)))
                            if (root.hoveredItemIndex !== idx) {
                                root.hoveredItemIndex = idx
                                if (root.dockItems.length > idx) {
                                    tooltipDelayTimer.stop()
                                    tooltipDelayTimer.pendingData = root.dockItems[idx]
                                    tooltipDelayTimer.pendingIndex = idx
                                    if (root.hoveredItemData !== null) {
                                        root.hoveredItemData = root.dockItems[idx]
                                    } else {
                                        tooltipDelayTimer.restart()
                                    }
                                }
                            }
                        }
                    }
                    onEntered: function() {
                        mouseInside = true
                        cursorCoord = root.isVertical ? mouseY : mouseX
                    }
                    onExited: {
                        mouseInside = false
                        root.hoveredItemIndex = -1
                        root.hoveredItemData = null
                        tooltipDelayTimer.stop()
                    }
                }

                Repeater {
                    model: root.dockItems

                    DockItem {
                        itemData: modelData
                        itemIndex: index
                        totalCount: root.itemsCount
                        barPosition: root.dockSide
                        shell: root.shell
                        iconBaseSize: root.dockIconSize
                        dockItemSize: root.dockItemSize
                        hoverEffect: root.dockHoverEffect
                        hoverScale: {
                            if (!dockHoverOverlay.mouseInside || root.isDraggingAny) return 1.0
                            if (root.dockHoverEffect === "none") return 1.0
                            if (root.dockHoverEffect === "lift") return 1.06
                            if (root.dockHoverEffect === "glow") return 1.15
                            if (root.dockHoverEffect === "pulse") return 1.10

                            var itemCenter = index * root.dockItemSize + root.dockItemSize / 2
                            var dist = Math.abs(dockHoverOverlay.cursorCoord - itemCenter)
                            var radius = root.dockItemSize * 3.2
                            if (dist >= radius) return 1.0
                            var factor = (1.0 + Math.cos(Math.PI * dist / radius)) / 2.0
                            var maxS = (root.dockHoverEffect === "bounce") ? root.dockHoverScale * 0.85 : root.dockHoverScale
                            var expansion = (maxS - 1.0) * factor
                            if (factor < 0.95) expansion *= 0.6
                            return 1.0 + expansion
                        }
                        dragScale: root.dockDragScale
                        showRunningDots: root.dockShowRunningDots
                        systemBorderSize: root.systemBorderSize
                        systemRounding: root.systemRounding
                        longPressDuration: root.dockLongPressDuration
                        iconTintMode: root.dockIconTintMode
                        iconTintColor: root.dockIconTintColor
                        iconTintStrength: root.dockIconTintStrength
                        isSelected: (root.activeMenuItem && root.activeMenuItem.appClass === modelData.appClass)
                            || (root.activeSystemItem && root.activeSystemItem.appClass === modelData.appClass)

                        onIsDraggingChanged: {
                            if (isDragging) {
                                tooltipDelayTimer.stop()
                                tooltipDelayTimer.pendingData = null
                                tooltipDelayTimer.pendingIndex = -1
                                root.hoveredItemData = null
                                root.hoveredItemIndex = -1
                                root.draggedIndex = index
                            } else if (root.draggedIndex === index) {
                                root.draggedIndex = -1
                            }
                        }

                        x: {
                            var baseX = root.isVertical ? 0 : index * root.dockItemSize
                            if (!dockHoverOverlay.mouseInside || root.isDraggingAny) return baseX
                            // lift: rise toward interior (~10px); glow/pulse/none stay in place
                            if (root.dockHoverEffect === "lift" && index === root.hoveredItemIndex) {
                                if (root.dockSide === "left") return baseX + 10
                                if (root.dockSide === "right") return baseX - 10
                                return baseX
                            }
                            // Neighbour push runs along the dock's long axis only: x for horizontal docks
                            if (root.isVertical) return baseX
                            if (root.dockHoverEffect !== "zoom" && root.dockHoverEffect !== "bounce") return baseX
                            var hoverIdx = root.hoveredItemIndex
                            if (index === hoverIdx) return baseX
                            var distFromHover = index - hoverIdx
                            var pushMagnitude = (hoverScale - 1.0) * root.dockItemSize * 0.20
                            return baseX + Math.sign(distFromHover) * pushMagnitude * Math.max(0, 3.5 - Math.abs(distFromHover))
                        }
                        y: {
                            var baseY = root.isVertical ? index * root.dockItemSize : 0
                            if (!dockHoverOverlay.mouseInside || root.isDraggingAny) return baseY
                            // lift: rise toward interior (~10px); glow/pulse/none stay in place
                            if (root.dockHoverEffect === "lift" && index === root.hoveredItemIndex) {
                                if (root.dockSide === "top") return baseY + 10
                                if (root.dockSide === "bottom") return baseY - 10
                                return baseY
                            }
                            // Neighbour push runs along the dock's long axis only: y for vertical docks
                            if (!root.isVertical) return baseY
                            if (root.dockHoverEffect !== "zoom" && root.dockHoverEffect !== "bounce") return baseY
                            var hoverIdx2 = root.hoveredItemIndex
                            if (index === hoverIdx2) return baseY
                            var distFromHover2 = index - hoverIdx2
                            var pushMagnitude2 = (hoverScale - 1.0) * root.dockItemSize * 0.20
                            return baseY + Math.sign(distFromHover2) * pushMagnitude2 * Math.max(0, 3.5 - Math.abs(distFromHover2))
                        }

                        onItemLeftClicked: function(item) {
                            root.activeMenuItem = null
                            if (item && item.isMinimized) {
                                root.restoreItem(item)
                            }
                        }

                        onItemLaunchRequested: function(item, superHeld) {
                            // Watcher must snapshot before the launch dispatch
                            if (item && root.shouldFloatForLaunch(superHeld)) root.floatNextWindowOfClass(String(item.appId || ""))
                            root.launchApp(item)
                        }

                        onItemFloatToggleRequested: function(item) {
                            // Toggle float/tile on the window a normal click would
                            // focus: the active one, or the cycle-next candidate.
                            // The shared toggle also resizes tiled->floating
                            // windows to floatingWindowScale and centers them.
                            if (!item) return
                            var wins = item.windows || []
                            var target = null
                            if (wins.length > 0) {
                                target = (item.isActive && wins.length > 1)
                                    ? DockModel.nextWindowAfterActive(wins, null)
                                    : wins[0]
                            } else {
                                var tops = item.toplevels || []
                                if (tops.length > 0) target = { toplevel: tops[0] }
                            }
                            if (!target || !target.address) return
                            root.toggleFloatForAddress(String(target.address))
                        }

                        onNewWindowRequested: function(item, superHeld) {
                            root.activeMenuItem = null
                            root.openNewWindowForItem(item, superHeld)
                        }

                        onItemRightClicked: function(item, targetItem, withSuper) {
                            if (withSuper) {
                                // Super held: toggle the System menu for this icon
                                if (root.activeSystemItem && root.activeSystemItem.appClass === item.appClass) {
                                    root.activeSystemItem = null
                                } else {
                                    root.activeMenuItem = null
                                    root.activeSystemItemIndex = index
                                    root.activeSystemItem = item
                                }
                            } else if (root.activeMenuItem && root.activeMenuItem.appClass === item.appClass) {
                                root.activeMenuItem = null
                            } else {
                                root.activeSystemItem = null
                                root.activeMenuItemIndex = index
                                root.activeMenuItem = item
                            }
                        }

                        onMoveRequested: function(fromIdx, toIdx) {
                            root.setPinned(DockModel.reorderPinned(root.pinnedIds, root.dockItems, fromIdx, toIdx))
                        }
                    }
                }
            }
        }
    }

    // 2. Hover Tooltip (Shown when hovering over an icon, floats cleanly above/below/beside dock depending on dockSide)
    PanelWindow {
        id: tooltipWindow
        screen: root.targetScreen
        visible: root.dockShowTooltips && root.hoveredItemData !== null && !root.isMenuOpen && !root.isSystemMenuOpen && !root.forceRemap

        WlrLayershell.namespace: "omarchy-dock-tooltip"
        WlrLayershell.layer: WlrLayer.Overlay
        exclusionMode: ExclusionMode.Ignore
        color: "transparent"

        anchors {
            top: root.dockSide === "top" ? true : (root.isVertical ? true : false)
            bottom: root.dockSide === "bottom" ? true : false
            left: root.dockSide === "left" ? true : (!root.isVertical ? true : false)
            right: root.dockSide === "right" ? true : false
        }

        margins {
            // Match the floating distance above/below/beside the main dock
            bottom: (!root.isVertical && root.dockSide === "bottom") ? ((Style.gapsOut || 5) + root.dockItemSize + 4 + root.dockEdgeNudge) : 0
            top: (!root.isVertical && root.dockSide === "top") ? ((Style.gapsOut || 5) + root.dockItemSize + 4 + root.dockEdgeNudge) : (root.isVertical ? root.calculatedTooltipTop : 0)
            right: (root.isVertical && root.dockSide === "right") ? ((Style.gapsOut || 5) + root.dockItemSize + 4 + root.dockEdgeNudge) : 0
            left: (root.isVertical && root.dockSide === "left") ? ((Style.gapsOut || 5) + root.dockItemSize + 4 + root.dockEdgeNudge) : (!root.isVertical ? root.calculatedTooltipLeft : 0)
        }

        implicitWidth: tooltipBubble.width
        implicitHeight: tooltipBubble.height

        Rectangle {
            id: tooltipBubble
            width: tooltipLabel.implicitWidth + 24
            height: tooltipLabel.implicitHeight + 12
            color: Commons.Color.composed("popups.background", "popups.background-alpha", Commons.Color.background, 0.95)
            border.width: root.systemBorderSize
            border.color: Commons.Color.accent
            radius: Math.min(8, root.systemRounding)
            antialiasing: true
            smooth: true

            Text {
                id: tooltipLabel
                anchors.centerIn: parent
                text: {
                    if (!root.hoveredItemData) return ""
                    var base = root.hoveredItemData.name
                    if (root.hoveredItemData.windowCount > 1) {
                        base += " — " + root.hoveredItemData.windowCount + " windows"
                    }
                    return base
                }
                textFormat: Text.PlainText
                font.family: Style.font.family
                font.pixelSize: 12
                font.bold: true
                color: Commons.Color.popups.text
            }
        }
    }

    // Exact geometric coordinate centering for the tooltip bubble — includes interior overflow offsets
    readonly property real calculatedTooltipLeft: {
        var s = root.targetScreen
        var screenW = s ? s.width : 1920
        var dockW = root.isVertical ? root.dockWindowThickness : root.dockSurfaceLength
        var dockLeft = (screenW - dockW) / 2
        var iconCenterX = root.isVertical
            ? dockLeft + root.dockWindowThickness / 2 + root.dockSurfaceHorizontalOffset
            : dockLeft + (root.dockWindowLength - root.dockContentLength) / 2 + root.hoveredItemIndex * root.dockItemSize + (root.dockItemSize - 4) / 2 + root.dockSurfaceHorizontalOffset
        var targetLeft = iconCenterX - tooltipBubble.width / 2
        return Math.round(Math.max(6, Math.min(screenW - tooltipBubble.width - 6, targetLeft)))
    }

    readonly property real calculatedTooltipTop: {
        var s = root.targetScreen
        var screenH = s ? s.height : 1080
        var dockH = root.isVertical ? root.dockSurfaceLength : root.dockWindowThickness
        var dockTop = (screenH - dockH) / 2
        var iconCenterY = root.isVertical
            ? dockTop + (root.dockWindowLength - root.dockContentLength) / 2 + root.hoveredItemIndex * root.dockItemSize + (root.dockItemSize - 4) / 2 + root.dockSurfaceVerticalOffset
            : dockTop + root.dockWindowThickness / 2 + root.dockSurfaceVerticalOffset
        var targetTop = iconCenterY - tooltipBubble.height / 2
        return Math.round(Math.max(6, Math.min(screenH - tooltipBubble.height - 6, targetTop)))
    }

    // 2. The Isolated Action Card Popup Overlay Window (Floats strictly centered over the clicked icon)
    PanelWindow {
        id: menuWindow
        screen: root.targetScreen
        visible: root.isMenuOpen && root.opened && root.pluginEnabled && !root.forceRemap

        WlrLayershell.namespace: "omarchy-dock-menu"
        WlrLayershell.layer: WlrLayer.Overlay
        exclusionMode: ExclusionMode.Ignore
        color: "transparent"

        anchors {
            top: root.dockSide === "top" ? true : (root.isVertical ? true : false)
            bottom: root.dockSide === "bottom" ? true : false
            left: root.dockSide === "left" ? true : (!root.isVertical ? true : false)
            right: root.dockSide === "right" ? true : false
        }

        margins {
            bottom: (!root.isVertical && root.dockSide === "bottom") ? ((Style.gapsOut || 5) + 52 + root.dockEdgeNudge) : 0
            top: (!root.isVertical && root.dockSide === "top") ? ((Style.gapsOut || 5) + 52 + root.dockEdgeNudge) : (root.isVertical ? root.calculatedMenuTop : 0)
            right: (root.isVertical && root.dockSide === "right") ? ((Style.gapsOut || 5) + 52 + root.dockEdgeNudge) : 0
            left: (root.isVertical && root.dockSide === "left") ? ((Style.gapsOut || 5) + 52 + root.dockEdgeNudge) : (!root.isVertical ? root.calculatedMenuLeft : 0)
        }

        implicitWidth: 260
        implicitHeight: root.actionMenuHeight

        // Visual Action Card
        Rectangle {
            anchors.centerIn: parent
            width: 252
            height: root.actionMenuHeight
            color: Commons.Color.composed("popups.background", "popups.background-alpha", Commons.Color.background, 0.96)
            border.width: root.systemBorderSize
            border.color: Commons.Color.accent
            radius: Math.min(10, root.systemRounding)
            antialiasing: true
            smooth: true

            // Vertical list layout for icon + label menu items
            ColumnLayout {
                id: actionCol
                anchors.fill: parent
                anchors.margins: 2
                spacing: 2

                // Actions header (shown on every app card, above Open New Window)
                Rectangle {
                    Layout.fillWidth: true
                    Layout.preferredHeight: 26
                    color: "transparent"

                    RowLayout {
                        anchors.fill: parent
                        anchors.leftMargin: 10

                        Text {
                            text: "Actions"
                            font.family: Style.font.family
                            font.pixelSize: 12
                            font.bold: true
                            color: Commons.Color.muted
                        }
                    }
                }

                // ＋ Open New Window Item (first row of the Actions section; merges a
                // matching [Desktop Action new-window] command when one exists)
                Rectangle {
                    Layout.fillWidth: true
                    Layout.preferredHeight: 32
                    radius: Math.min(6, root.systemRounding)
                    color: newMouse.containsMouse ? Style.hoverFillFor(Commons.Color.popups.text, Commons.Color.accent) : "transparent"

                    RowLayout {
                        anchors.fill: parent
                        anchors.leftMargin: 10
                        anchors.rightMargin: 10
                        spacing: 10

                        Text {
                            text: "＋"
                            font.family: Style.font.family
                            font.pixelSize: 13
                            font.bold: true
                            color: newMouse.containsMouse ? Commons.Color.accent : Commons.Color.popups.text
                        }

                        Text {
                            Layout.fillWidth: true
                            text: "Open New Window"
                            font.family: Style.font.family
                            font.pixelSize: 13
                            color: newMouse.containsMouse ? Commons.Color.accent : Commons.Color.popups.text
                            elide: Text.ElideRight
                        }
                    }

                    MouseArea {
                        id: newMouse
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: {
                            // Same semantics as middle-click: merged desktop action
                            // when defined, else force a new instance. Holding Alt
                            // floats the window that appears.
                            var alt = (mouse.modifiers & Qt.AltModifier) !== 0
                            root.openNewWindowForItem(root.activeMenuItem, alt)
                            root.activeMenuItem = null
                        }
                    }
                }

                // Desktop-file action rows (new-window actions are merged into the ＋ row above)
                Repeater {
                    model: root.listedMenuActions

                    delegate: Rectangle {
                        id: actRow
                        required property var modelData
                        readonly property var actionData: modelData || null
                        Layout.fillWidth: true
                        Layout.preferredHeight: 32
                        radius: Math.min(6, root.systemRounding)
                        color: actRowMouse.containsMouse ? Style.hoverFillFor(Commons.Color.popups.text, Commons.Color.accent) : "transparent"

                        RowLayout {
                            anchors.fill: parent
                            anchors.leftMargin: 10
                            anchors.rightMargin: 10
                            spacing: 10

                            Text {
                                text: "▸"
                                font.family: Style.font.family
                                font.pixelSize: 13
                                color: actRowMouse.containsMouse ? Commons.Color.accent : Commons.Color.muted
                            }

                            Text {
                                Layout.fillWidth: true
                                text: actRow.actionData ? String(actRow.actionData.name || actRow.actionData.id || "Action") : ""
                                textFormat: Text.PlainText
                                font.family: Style.font.family
                                font.pixelSize: 13
                                color: actRowMouse.containsMouse ? Commons.Color.accent : Commons.Color.popups.text
                                elide: Text.ElideRight
                            }
                        }

                        MouseArea {
                            id: actRowMouse
                            anchors.fill: parent
                            hoverEnabled: true
                            cursorShape: Qt.PointingHandCursor
                            onClicked: {
                                root.launchDesktopAction(actRow.actionData)
                                root.activeMenuItem = null
                            }
                        }
                    }
                }

                // ✕ Close Window Item (single-window running apps only;
                // multi-window apps get "Close All Windows" instead)
                Rectangle {
                    visible: !!root.activeMenuItem && root.activeMenuItem.isRunning === true
                        && Number(root.activeMenuItem.windowCount) < 2
                    Layout.fillWidth: true
                    Layout.preferredHeight: visible ? 32 : 0
                    radius: Math.min(6, root.systemRounding)
                    color: closeMouse.containsMouse ? Style.hoverFillFor(Commons.Color.urgent, Commons.Color.urgent) : "transparent"

                    RowLayout {
                        anchors.fill: parent
                        anchors.leftMargin: 10
                        anchors.rightMargin: 10
                        spacing: 10

                        Text {
                            text: "✕"
                            font.family: Style.font.family
                            font.pixelSize: 11
                            font.bold: true
                            color: closeMouse.containsMouse ? Commons.Color.urgent : Commons.Color.popups.text
                        }

                        Text {
                            Layout.fillWidth: true
                            text: "Close Window"
                            font.family: Style.font.family
                            font.pixelSize: 13
                            color: closeMouse.containsMouse ? Commons.Color.urgent : Commons.Color.popups.text
                            elide: Text.ElideRight
                        }
                    }

                    MouseArea {
                        id: closeMouse
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: {
                            root.closeWindow(root.activeWindowOf(root.activeMenuItem))
                        }
                    }
                }

                // ✕✕ Close All Windows Item (if running with multiple windows)
                Rectangle {
                    visible: !!root.activeMenuItem && root.activeMenuItem.isRunning === true && Number(root.activeMenuItem.windowCount) > 1
                    Layout.fillWidth: true
                    Layout.preferredHeight: visible ? 32 : 0
                    radius: Math.min(6, root.systemRounding)
                    color: closeAllMouse.containsMouse ? Style.hoverFillFor(Commons.Color.urgent, Commons.Color.urgent) : "transparent"

                    RowLayout {
                        anchors.fill: parent
                        anchors.leftMargin: 10
                        anchors.rightMargin: 10
                        spacing: 10

                        Text {
                            text: "✕"
                            font.family: Style.font.family
                            font.pixelSize: 11
                            font.bold: true
                            color: closeAllMouse.containsMouse ? Commons.Color.urgent : Commons.Color.popups.text
                        }

                        Text {
                            Layout.fillWidth: true
                            text: "Close All Windows"
                            font.family: Style.font.family
                            font.pixelSize: 13
                            color: closeAllMouse.containsMouse ? Commons.Color.urgent : Commons.Color.popups.text
                            elide: Text.ElideRight
                        }
                    }

                    MouseArea {
                        id: closeAllMouse
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: {
                            root.closeAllWindows(root.activeMenuItem)
                        }
                    }
                }

                // 🗕 / 🗗 Minimize ↔ Restore Item (if running)
                Rectangle {
                    visible: !!root.activeMenuItem && root.activeMenuItem.isRunning === true
                    Layout.fillWidth: true
                    Layout.preferredHeight: visible ? 32 : 0
                    radius: Math.min(6, root.systemRounding)
                    color: minMouse.containsMouse ? Style.hoverFillFor(Commons.Color.popups.text, Commons.Color.accent) : "transparent"

                    RowLayout {
                        anchors.fill: parent
                        anchors.leftMargin: 10
                        anchors.rightMargin: 10
                        spacing: 10

                        Text {
                            text: (root.activeMenuItem && root.activeMenuItem.isMinimized) ? "🗗" : "🗕"
                            font.family: Style.font.family
                            font.pixelSize: 11
                            font.bold: true
                            color: minMouse.containsMouse ? Commons.Color.accent : Commons.Color.popups.text
                        }

                        Text {
                            Layout.fillWidth: true
                            text: {
                                var item = root.activeMenuItem
                                var all = !!item && Number(item.windowCount) >= 2
                                if (!item) return "Minimize to Dock"
                                return item.isMinimized
                                    ? (all ? "Restore All from Dock" : "Restore from Dock")
                                    : (all ? "Minimize All to Dock" : "Minimize to Dock")
                            }
                            font.family: Style.font.family
                            font.pixelSize: 13
                            color: minMouse.containsMouse ? Commons.Color.accent : Commons.Color.popups.text
                            elide: Text.ElideRight
                        }
                    }

                    MouseArea {
                        id: minMouse
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: {
                            if (root.activeMenuItem && root.activeMenuItem.appId) {
                                if (root.activeMenuItem.isMinimized) {
                                    root.restoreItem(root.activeMenuItem)
                                } else {
                                    root.minimizeItem(root.activeMenuItem)
                                }
                            }
                            root.activeMenuItem = null
                        }
                    }
                }

                // Windows List Header (if running with two-plus windows)
                Rectangle {
                    visible: root.showWindowList
                    Layout.fillWidth: true
                    Layout.preferredHeight: visible ? 26 : 0
                    color: "transparent"

                    RowLayout {
                        anchors.fill: parent
                        anchors.leftMargin: 10
                        anchors.rightMargin: 10
                        spacing: 8

                        Text {
                            text: "Windows"
                            font.family: Style.font.family
                            font.pixelSize: 10
                            font.bold: true
                            color: Commons.Color.muted
                        }

                        Rectangle {
                            Layout.fillWidth: true
                            Layout.preferredHeight: 1
                            Layout.alignment: Qt.AlignVCenter
                            color: Commons.Color.composed("bar.text", "bar.text-alpha", Commons.Color.bar.text, 0.15)
                        }

                        Text {
                            text: root.activeMenuItem ? String(root.activeMenuItem.windowCount) : ""
                            font.family: Style.font.family
                            font.pixelSize: 10
                            color: Commons.Color.muted
                        }
                    }
                }

                // Scrollable Window List (if running with two-plus windows)
                Item {
                    visible: root.showWindowList
                    Layout.fillWidth: true
                    Layout.preferredHeight: visible ? root.winListRows * 26 : 0

                    ListView {
                        id: winListView
                        anchors.fill: parent
                        anchors.rightMargin: 4
                        model: (root.activeMenuItem && root.activeMenuItem.windows) || []
                        clip: true
                        interactive: root.activeMenuItem && root.activeMenuItem.windows.length > root.winListRows
                        boundsBehavior: Flickable.StopAtBounds

                        delegate: Rectangle {
                            required property var modelData
                            readonly property bool isActiveWin: modelData && modelData.active === true
                            readonly property bool rowHover: winRowArea.containsMouse
                            width: winListView.width
                            height: 26
                            radius: 5
                            color: rowHover ? Style.hoverFillFor(Commons.Color.popups.text, Commons.Color.accent) : (isActiveWin ? Commons.Color.composed("accent", "accent-alpha", Commons.Color.accent, 0.16) : "transparent")

                            MouseArea {
                                id: winRowArea
                                anchors.fill: parent
                                hoverEnabled: true
                                cursorShape: Qt.PointingHandCursor
                                onClicked: root.activateWindow(modelData)
                            }

                            RowLayout {
                                anchors.fill: parent
                                anchors.leftMargin: 8
                                anchors.rightMargin: 4
                                spacing: 6

                                Text {
                                    text: modelData && modelData.workspaceName ? "[" + modelData.workspaceName + "]" : ""
                                    textFormat: Text.PlainText
                                    font.family: Style.font.family
                                    font.pixelSize: 9
                                    color: Commons.Color.muted
                                }

                                Text {
                                    Layout.fillWidth: true
                                    text: {
                                        var t = (modelData && modelData.title) ? modelData.title : "(untitled)"
                                        var grp = root.activeMenuItem && root.activeMenuItem.isGroup === true
                                        if (!grp || !modelData || !modelData.toplevel) return t
                                        var an = String(modelData.toplevel.appId || "")
                                        try {
                                            var e = DockModel.entryFor(root.appRows, an)
                                            if (e && root.shell && root.shell.appLibrary) an = root.shell.appLibrary.entryName(e) || an
                                        } catch (err) {}
                                        return an ? ("[" + an + "] " + t) : t
                                    }
                                    textFormat: Text.PlainText
                                    font.family: Style.font.family
                                    font.pixelSize: 12
                                    elide: Text.ElideRight
                                    color: isActiveWin ? Commons.Color.accent : Commons.Color.popups.text
                                }

                                // Per-window tile ↔ float pill (hover-revealed)
                                Rectangle {
                                    visible: winRowArea.containsMouse
                                    width: 16
                                    height: 16
                                    radius: 8
                                    color: floatWinArea.containsMouse ? Commons.Color.accent : Style.hoverFillFor(Commons.Color.popups.text, Commons.Color.accent)

                                    Text {
                                        anchors.centerIn: parent
                                        text: "⧉"
                                        font.family: Style.font.family
                                        font.pixelSize: 9
                                        font.bold: true
                                        color: floatWinArea.containsMouse ? Commons.Color.background : Commons.Color.popups.text
                                    }

                                    MouseArea {
                                        id: floatWinArea
                                        anchors.fill: parent
                                        hoverEnabled: true
                                        cursorShape: Qt.PointingHandCursor
                                        onClicked: root.toggleWindowFloat(modelData)
                                    }
                                }

                                // Per-window minimize ↔ restore pill (hover-revealed)
                                Rectangle {
                                    visible: winRowArea.containsMouse
                                    width: 16
                                    height: 16
                                    radius: 8
                                    // Solid accent on hover; faint wash at rest — glyph uses
                                    // full-strength colors so it never blends into the fill
                                    color: dockWinArea.containsMouse ? Commons.Color.accent : Style.hoverFillFor(Commons.Color.popups.text, Commons.Color.accent)

                                    Text {
                                        anchors.centerIn: parent
                                        text: (modelData && modelData.isDocked) ? "🗗" : "🗕"
                                        font.family: Style.font.family
                                        font.pixelSize: 9
                                        font.bold: true
                                        color: dockWinArea.containsMouse ? Commons.Color.background : Commons.Color.popups.text
                                    }

                                    MouseArea {
                                        id: dockWinArea
                                        anchors.fill: parent
                                        hoverEnabled: true
                                        cursorShape: Qt.PointingHandCursor
                                        onClicked: {
                                            if (modelData && modelData.isDocked) {
                                                root.restoreWindow(modelData)
                                            } else {
                                                root.minimizeWindow(modelData)
                                            }
                                        }
                                    }
                                }

                                Rectangle {
                                    visible: winRowArea.containsMouse
                                    width: 16
                                    height: 16
                                    radius: 8
                                    color: closeWinArea.containsMouse ? Commons.Color.urgent : Style.hoverFillFor(Commons.Color.popups.text, Commons.Color.accent)

                                    Text {
                                        anchors.centerIn: parent
                                        text: "✕"
                                        font.family: Style.font.family
                                        font.pixelSize: 9
                                        font.bold: true
                                        color: closeWinArea.containsMouse ? Commons.Color.background : Commons.Color.popups.text
                                    }

                                    MouseArea {
                                        id: closeWinArea
                                        anchors.fill: parent
                                        hoverEnabled: true
                                        cursorShape: Qt.PointingHandCursor
                                        onClicked: root.closeWindow(modelData)
                                    }
                                }
                            }
                        }

                        // Thin accent scrollbar (only when content overflows)
                        Rectangle {
                            id: winScrollBar
                            visible: winListView.contentHeight > winListView.height
                            width: 3
                            height: Math.max(12, winListView.height * (winListView.height / winListView.contentHeight))
                            x: winListView.width - 3
                            y: winListView.contentY * (winListView.height / winListView.contentHeight)
                            radius: 1.5
                            color: Commons.Color.composed("bar.text", "bar.text-alpha", Commons.Color.bar.text, 0.45)
                        }
                    }
                }

            }
        }
    }

    // 2b. Super-held System Menu (floats centered over the clicked icon, same as the app menu)
    PanelWindow {
        id: systemMenuWindow
        screen: root.targetScreen
        visible: root.isSystemMenuOpen && root.opened && root.pluginEnabled && !root.forceRemap

        WlrLayershell.namespace: "omarchy-dock-menu"
        WlrLayershell.layer: WlrLayer.Overlay
        exclusionMode: ExclusionMode.Ignore
        color: "transparent"

        anchors {
            top: root.dockSide === "top" ? true : (root.isVertical ? true : false)
            bottom: root.dockSide === "bottom" ? true : false
            left: root.dockSide === "left" ? true : (!root.isVertical ? true : false)
            right: root.dockSide === "right" ? true : false
        }

        margins {
            bottom: (!root.isVertical && root.dockSide === "bottom") ? ((Style.gapsOut || 5) + 52 + root.dockEdgeNudge) : 0
            top: (!root.isVertical && root.dockSide === "top") ? ((Style.gapsOut || 5) + 52 + root.dockEdgeNudge) : (root.isVertical ? root.calculatedMenuTop : 0)
            right: (root.isVertical && root.dockSide === "right") ? ((Style.gapsOut || 5) + 52 + root.dockEdgeNudge) : 0
            left: (root.isVertical && root.dockSide === "left") ? ((Style.gapsOut || 5) + 52 + root.dockEdgeNudge) : (!root.isVertical ? root.calculatedMenuLeft : 0)
        }

        implicitWidth: 260
        implicitHeight: root.systemMenuHeight

        // Visual System Card
        Rectangle {
            anchors.centerIn: parent
            width: 252
            height: root.systemMenuHeight
            color: Commons.Color.composed("popups.background", "popups.background-alpha", Commons.Color.background, 0.96)
            border.width: root.systemBorderSize
            border.color: Commons.Color.accent
            radius: Math.min(10, root.systemRounding)
            antialiasing: true
            smooth: true

            ColumnLayout {
                anchors.fill: parent
                anchors.margins: 2
                spacing: 2

                // ★ / ☆ Star Pin / Unpin Item
                Rectangle {
                    Layout.fillWidth: true
                    Layout.preferredHeight: 32
                    radius: Math.min(6, root.systemRounding)
                    color: sysPinMouse.containsMouse ? Style.hoverFillFor(Commons.Color.popups.text, Commons.Color.accent) : "transparent"

                    RowLayout {
                        anchors.fill: parent
                        anchors.leftMargin: 10
                        anchors.rightMargin: 10
                        spacing: 10

                        Text {
                            text: (root.activeSystemItem && root.activeSystemItem.isPinned) ? "★" : "☆"
                            font.family: Style.font.family
                            font.pixelSize: 14
                            font.bold: true
                            color: (root.activeSystemItem && root.activeSystemItem.isPinned)
                                ? Commons.Color.accent
                                : (sysPinMouse.containsMouse ? Commons.Color.accent : Commons.Color.popups.text)
                        }

                        Text {
                            Layout.fillWidth: true
                            text: (root.activeSystemItem && root.activeSystemItem.isPinned) ? "Unpin from Dock" : "Pin to Dock"
                            font.family: Style.font.family
                            font.pixelSize: 13
                            color: sysPinMouse.containsMouse ? Commons.Color.accent : Commons.Color.popups.text
                            elide: Text.ElideRight
                        }
                    }

                    MouseArea {
                        id: sysPinMouse
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: {
                            if (!root.activeSystemItem) return
                            root.setPinned(DockModel.togglePinned(root.pinnedIds, root.activeSystemItem.appId))
                            root.activeSystemItem = null
                        }
                    }
                }

                // 🎨 Change Icon Item (moved from the app action card)
                Rectangle {
                    Layout.fillWidth: true
                    Layout.preferredHeight: 32
                    radius: Math.min(6, root.systemRounding)
                    color: sysIconMouse.containsMouse ? Style.hoverFillFor(Commons.Color.popups.text, Commons.Color.accent) : "transparent"

                    RowLayout {
                        anchors.fill: parent
                        anchors.leftMargin: 10
                        anchors.rightMargin: 10
                        spacing: 10

                        Text {
                            text: "🎨"
                            font.family: Style.font.family
                            font.pixelSize: 12
                            color: sysIconMouse.containsMouse ? Commons.Color.accent : Commons.Color.popups.text
                        }

                        Text {
                            Layout.fillWidth: true
                            text: "Change Icon"
                            font.family: Style.font.family
                            font.pixelSize: 13
                            color: sysIconMouse.containsMouse ? Commons.Color.accent : Commons.Color.popups.text
                            elide: Text.ElideRight
                        }
                    }

                    MouseArea {
                        id: sysIconMouse
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: {
                            if (root.activeSystemItem) {
                                iconInputDialog.targetItem = root.activeSystemItem
                                iconInputText.text = IconResolver.getCustomIcon(root.activeSystemItem.appId) || root.activeSystemItem.icon || ""
                                iconInputDialog.visible = true
                            }
                            root.activeSystemItem = null
                        }
                    }
                }
            }
        }
    }

    // 3. Blank Space Context Menu Window
    PanelWindow {
        id: dockMenuWindow
        screen: root.targetScreen
        visible: root.isDockMenuOpen && root.opened && root.pluginEnabled && !root.forceRemap

        WlrLayershell.namespace: "omarchy-dock-menu"
        WlrLayershell.layer: WlrLayer.Overlay
        exclusionMode: ExclusionMode.Ignore
        color: "transparent"

        anchors {
            top: root.dockSide === "top" ? true : (root.isVertical ? true : false)
            bottom: root.dockSide === "bottom" ? true : false
            left: root.dockSide === "left" ? true : (!root.isVertical ? true : false)
            right: root.dockSide === "right" ? true : false
        }

        margins {
            bottom: (!root.isVertical && root.dockSide === "bottom") ? ((Style.gapsOut || 5) + 52 + root.dockEdgeNudge) : 0
            top: (!root.isVertical && root.dockSide === "top") ? ((Style.gapsOut || 5) + 52 + root.dockEdgeNudge) : (root.isVertical ? root.calculatedMenuTop : 0)
            right: (root.isVertical && root.dockSide === "right") ? ((Style.gapsOut || 5) + 52 + root.dockEdgeNudge) : 0
            left: (root.isVertical && root.dockSide === "left") ? ((Style.gapsOut || 5) + 52 + root.dockEdgeNudge) : (!root.isVertical ? root.calculatedMenuLeft : 0)
        }

        implicitWidth: 260
        implicitHeight: 3 * 32 + 20

        Rectangle {
            anchors.centerIn: parent
            width: 252
            height: 1 * 32 + 12
            color: Commons.Color.composed("popups.background", "popups.background-alpha", Commons.Color.background, 0.96)
            border.width: root.systemBorderSize
            border.color: Commons.Color.accent
            radius: Math.min(10, root.systemRounding)
            antialiasing: true
            smooth: true

            ColumnLayout {
                anchors.fill: parent
                anchors.margins: 2
                spacing: 2

                

                

                // ⚙ Configure Dock Settings
                Rectangle {
                    Layout.fillWidth: true
                    Layout.preferredHeight: 32
                    radius: Math.min(6, root.systemRounding)
                    color: cfgMouse.containsMouse ? Style.hoverFillFor(Commons.Color.popups.text, Commons.Color.accent) : "transparent"

                    RowLayout {
                        anchors.fill: parent
                        anchors.leftMargin: 10
                        anchors.rightMargin: 10
                        spacing: 10

                        Text {
                            text: "⚙"
                            font.family: Style.font.family
                            font.pixelSize: 13
                            color: cfgMouse.containsMouse ? Commons.Color.accent : Commons.Color.popups.text
                        }

                        Text {
                            Layout.fillWidth: true
                            text: "Configure Dock"
                            font.family: Style.font.family
                            font.pixelSize: 13
                            color: cfgMouse.containsMouse ? Commons.Color.accent : Commons.Color.popups.text
                            elide: Text.ElideRight
                        }
                    }

                    MouseArea {
                        id: cfgMouse
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: {
                            Util.execDetached("uwsm-app -- ${EDITOR:-micro} " + Util.shellQuote(root.settingsPath) + " || ${EDITOR:-micro} " + Util.shellQuote(root.settingsPath) + " || xdg-open " + Util.shellQuote(root.settingsPath))
                            root.isDockMenuOpen = false
                        }
                    }
                }
            }
        }
    }

    // Popup for setting custom icon
    PanelWindow {
        id: iconInputDialog
        property var targetItem: null
        // Warn-but-allow validation state: non-empty means show warning,
        // Save still persists so users are never blocked.
        property string validationError: ""
        visible: false

        WlrLayershell.namespace: "omarchy-dock-dialog"
        WlrLayershell.layer: WlrLayer.Overlay
        // Layer surfaces get no keyboard by default; OnDemand grants it on click
        // so the path TextInput can actually be typed into
        WlrLayershell.keyboardFocus: WlrKeyboardFocus.OnDemand
        exclusionMode: ExclusionMode.Ignore
        color: "transparent"

        anchors.top: true
        anchors.left: true
        anchors.right: true
        anchors.bottom: true

        // Expand ~/ via HOME so the probe and preview see a real path.
        function localPathForValue(v) {
            var stripped = IconResolver.stripFileScheme(v)
            if (stripped.slice(0, 2) === "~/") {
                var home = String(Quickshell.env("HOME") || "")
                if (home.length > 0) return home + stripped.slice(1)
            }
            return stripped
        }

        // Synchronous part: syntax via IconResolver + theme-name lookup.
        // File existence is async (iconExistsProbe) and only sets a warning.
        function revalidateIconInput() {
            var raw = String(iconInputText.text || "")
            var syntaxErr = IconResolver.validateCustomIconSyntax(raw)
            if (syntaxErr) {
                iconInputDialog.validationError = syntaxErr
                return
            }
            var kind = IconResolver.classifyCustomIcon(raw)
            if (kind === "empty") {
                iconInputDialog.validationError = ""
                return
            }
            if (kind === "file") {
                var lp = iconInputDialog.localPathForValue(raw)
                if (!lp || lp.charAt(0) !== "/") {
                    iconInputDialog.validationError = "File path must be absolute or file://."
                    return
                }
                // Clear any stale warning; the probe re-sets it if missing.
                iconInputDialog.validationError = ""
                iconExistsProbe.wantPath = lp
                iconProbeDebounce.restart()
                return
            }
            // Theme name: best-effort existence via Quickshell + appLibrary.
            var name = raw.trim()
            var found = false
            try {
                var p = Quickshell.iconPath(name, true)
                if (p && p.length > 0 && p.indexOf("application-x-executable") === -1) found = true
            } catch (e) {}
            if (!found) {
                try {
                    var lib = (root.shell && root.shell.appLibrary) ? root.shell.appLibrary : null
                    var q = (lib && typeof lib.iconSource === "function") ? String(lib.iconSource(name) || "") : ""
                    if (q && q.length > 0 && q.indexOf("application-x-executable") === -1) found = true
                } catch (e2) {}
            }
            iconInputDialog.validationError = found ? "" : ("Theme icon \u201C" + name + "\u201D not found \u2014 saving keeps the fallback glyph until fixed.")
        }

        function runIconProbe(path) {
            iconExistsProbe.command = ["python3", "-c",
                "import os, sys\n"
                + "p = sys.argv[1] if len(sys.argv) > 1 else ''\n"
                + "try:\n"
                + "    print('yes' if os.path.isfile(p) else 'no')\n"
                + "except Exception:\n"
                + "    print('no')\n",
                String(path)]
            iconExistsProbe.running = true
        }

        function saveIconEntry() {
            if (iconInputDialog.targetItem && iconInputDialog.targetItem.appId) {
                var v = String(iconInputText.text || "").trim()
                IconResolver.setCustomIcon(iconInputDialog.targetItem.appId, v)
                root.saveCustomIcons()
                root.updateDockItems()
            }
            iconInputDialog.visible = false
        }

        function clearIconEntry() {
            if (iconInputDialog.targetItem && iconInputDialog.targetItem.appId) {
                IconResolver.setCustomIcon(iconInputDialog.targetItem.appId, "")
                root.saveCustomIcons()
                root.updateDockItems()
            }
            iconInputDialog.visible = false
        }

        function cancelIconEntry() {
            iconInputDialog.visible = false
        }

        onVisibleChanged: {
            if (visible) {
                iconInputDialog.validationError = ""
                iconInputDialog.revalidateIconInput()
                iconInputText.forceActiveFocus()
            } else {
                iconProbeDebounce.stop()
            }
        }

        // Async file-existence probe (argv-passed path, no shell interpolation).
        // Warn-but-allow: a missing file only sets validationError.
        Process {
            id: iconExistsProbe
            property string wantPath: ""
            stdout: StdioCollector {
                waitForEnd: true
                onStreamFinished: {
                    var current = ""
                    try {
                        current = iconInputDialog.localPathForValue(iconInputText.text)
                    } catch (e) { current = "" }
                    if (current !== iconExistsProbe.wantPath) return
                    if (!iconInputDialog.visible) return
                    // Don't overwrite a harder syntax error raised meanwhile.
                    var syntax = IconResolver.validateCustomIconSyntax(iconInputText.text)
                    if (syntax) {
                        iconInputDialog.validationError = syntax
                        return
                    }
                    var out = String(text || "").trim()
                    if (out !== "yes") {
                        iconInputDialog.validationError = "File not found \u2014 saving keeps the fallback icon until fixed."
                    } else if (iconInputDialog.validationError.indexOf("File not found") === 0
                        || iconInputDialog.validationError.indexOf("Checking") === 0) {
                        iconInputDialog.validationError = ""
                    }
                }
            }
        }

        Timer {
            id: iconProbeDebounce
            interval: 250
            repeat: false
            onTriggered: {
                var lp = String(iconExistsProbe.wantPath || "")
                if (!iconInputDialog.visible || !lp) return
                if (iconExistsProbe.running) {
                    // Probe busy (rapid typing): retry after it settles.
                    iconProbeDebounce.restart()
                    return
                }
                iconInputDialog.runIconProbe(lp)
            }
        }

        MouseArea {
            anchors.fill: parent
            onClicked: iconInputDialog.visible = false
        }

        Rectangle {
            anchors.centerIn: parent
            width: 320
            height: 224
            color: Commons.Color.composed("popups.background", "popups.background-alpha", Commons.Color.background, 0.98)
            border.width: root.systemBorderSize
            border.color: Commons.Color.accent
            radius: root.systemRounding
            antialiasing: true
            smooth: true

            MouseArea {
                anchors.fill: parent
                // absorb clicks inside dialog
            }

            ColumnLayout {
                anchors.fill: parent
                anchors.margins: 16
                spacing: 10

                Text {
                    Layout.fillWidth: true
                    text: iconInputDialog.targetItem ? ("Set Custom Icon: " + iconInputDialog.targetItem.name) : "Set Custom Icon"
                    textFormat: Text.PlainText
                    font.family: Style.font.family
                    font.bold: true
                    font.pixelSize: 14
                    color: Commons.Color.popups.text
                    elide: Text.ElideRight
                }

                Rectangle {
                    Layout.fillWidth: true
                    height: 32
                    color: Commons.Color.composed("bar.background", "bar.background-alpha", Commons.Color.background, 0.9)
                    border.width: 1
                    border.color: Commons.Color.accent
                    radius: 6

                    TextInput {
                        id: iconInputText
                        anchors.fill: parent
                        anchors.margins: 6
                        font.family: Style.font.family
                        font.pixelSize: 14
                        color: Commons.Color.popups.text
                        selectByMouse: true
                        clip: true
                        focus: true
                        onTextChanged: iconInputDialog.revalidateIconInput()
                        Keys.onReturnPressed: iconInputDialog.saveIconEntry()
                        Keys.onEnterPressed: iconInputDialog.saveIconEntry()
                        Keys.onEscapePressed: iconInputDialog.cancelIconEntry()
                    }

                    // Placeholder hint (plain TextInput has no placeholderText)
                    Text {
                        anchors.fill: parent
                        anchors.margins: 6
                        visible: iconInputText.text.length === 0
                        text: "icon-name or /path/to/icon.png"
                        font.family: Style.font.family
                        font.pixelSize: 14
                        color: Commons.Color.muted
                        elide: Text.ElideRight
                    }
                }

                // Live preview + inline warning (warn-but-allow, Save stays enabled)
                RowLayout {
                    Layout.fillWidth: true
                    spacing: 10
                    visible: String(iconInputText.text || "").trim().length > 0

                    Image {
                        id: iconPreview
                        Layout.preferredWidth: 32
                        Layout.preferredHeight: 32
                        sourceSize.width: 64
                        sourceSize.height: 64
                        fillMode: Image.PreserveAspectFit
                        smooth: true
                        mipmap: true
                        asynchronous: true
                        source: {
                            var raw = String(iconInputText.text || "").trim()
                            if (!raw) return ""
                            var kind = IconResolver.classifyCustomIcon(raw)
                            if (kind === "file") {
                                var lp = ""
                                try { lp = iconInputDialog.localPathForValue(raw) } catch (e) { lp = "" }
                                if (lp && lp.charAt(0) === "/") return "file://" + lp
                                return ""
                            }
                            if (kind === "theme") {
                                try {
                                    var lib = (root.shell && root.shell.appLibrary) ? root.shell.appLibrary : null
                                    var q = (lib && typeof lib.iconSource === "function") ? String(lib.iconSource(raw.trim()) || "") : ""
                                    if (q && q.length > 0 && q.indexOf("application-x-executable") === -1) return q
                                } catch (e) {}
                                try {
                                    var p = Quickshell.iconPath(raw.trim(), true)
                                    if (p && p.length > 0) return p
                                } catch (e2) {}
                            }
                            return ""
                        }
                    }

                    Text {
                        Layout.fillWidth: true
                        Layout.alignment: Qt.AlignVCenter
                        visible: iconInputDialog.validationError !== ""
                        text: iconInputDialog.validationError
                        textFormat: Text.PlainText
                        font.family: Style.font.family
                        font.pixelSize: 12
                        color: Commons.Color.accent
                        wrapMode: Text.Wrap
                        elide: Text.ElideRight
                        maximumLineCount: 2
                    }

                    Text {
                        Layout.fillWidth: true
                        Layout.alignment: Qt.AlignVCenter
                        visible: iconInputDialog.validationError === "" && iconPreview.status === Image.Ready
                        text: "Looks good \u2014 Save applies it to the dock."
                        font.family: Style.font.family
                        font.pixelSize: 12
                        color: Commons.Color.muted
                        elide: Text.ElideRight
                    }
                }

                RowLayout {
                    Layout.alignment: Qt.AlignRight
                    spacing: 8

                    Rectangle {
                        width: 70
                        height: 28
                        radius: 6
                        color: clearMouse.containsMouse ? Style.hoverFillFor(Commons.Color.popups.text, Commons.Color.accent) : "transparent"
                        border.width: 1
                        border.color: Commons.Color.muted

                        Text {
                            anchors.centerIn: parent
                            text: "Clear"
                            font.family: Style.font.family
                            font.pixelSize: 12
                            color: Commons.Color.popups.text
                        }

                        MouseArea {
                            id: clearMouse
                            anchors.fill: parent
                            hoverEnabled: true
                            cursorShape: Qt.PointingHandCursor
                            onClicked: iconInputDialog.clearIconEntry()
                        }
                    }

                    Rectangle {
                        width: 70
                        height: 28
                        radius: 6
                        color: cancelMouse.containsMouse ? Style.hoverFillFor(Commons.Color.popups.text, Commons.Color.accent) : "transparent"
                        border.width: 1
                        border.color: Commons.Color.muted

                        Text {
                            anchors.centerIn: parent
                            text: "Cancel"
                            font.family: Style.font.family
                            font.pixelSize: 12
                            color: Commons.Color.popups.text
                        }

                        MouseArea {
                            id: cancelMouse
                            anchors.fill: parent
                            hoverEnabled: true
                            cursorShape: Qt.PointingHandCursor
                            onClicked: iconInputDialog.cancelIconEntry()
                        }
                    }

                    Rectangle {
                        width: 70
                        height: 28
                        radius: 6
                        color: okMouse.containsMouse ? Style.hoverFillFor(Commons.Color.accent, Commons.Color.accent) : Commons.Color.accent

                        Text {
                            anchors.centerIn: parent
                            text: "Save"
                            font.family: Style.font.family
                            font.bold: true
                            font.pixelSize: 12
                            color: Commons.Color.background
                        }

                        MouseArea {
                            id: okMouse
                            anchors.fill: parent
                            hoverEnabled: true
                            cursorShape: Qt.PointingHandCursor
                            onClicked: iconInputDialog.saveIconEntry()
                        }
                    }
                }
            }
        }
    }
}
