import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Services.UPower
import Quickshell.Wayland
import "Model.js" as Model
import "components"

// Headless half of ROG Deck. It stays loaded whether or not the bar widget
// is placed: it owns the one status poller every panel reads from, runs
// actions through bin/rog-deck, keeps the settings file, and does the jobs
// that must happen with the panel closed: keyboard auto-off, putting Fn lock
// back after login, following the charger for the Auto refresh rate and
// Battery saver, holding Silent's CPU limit and full speed on the charger,
// and re-applying the keyboard effect after a theme change.
// It also answers `omarchy-shell io.github.t3lluz.rog-deck …`.
Item {
  id: root

  // Injected by omarchy-shell.
  property var shell: null

  readonly property string pluginId: "io.github.t3lluz.rog-deck"
  readonly property string backend: String(Qt.resolvedUrl("bin/rog-deck")).replace(/^file:\/\//, "")
  readonly property string home: Quickshell.env("HOME")
  readonly property string configDir: (Quickshell.env("XDG_CONFIG_HOME") || home + "/.config") + "/rog-deck"
  readonly property string settingsPath: configDir + "/settings.json"
  readonly property string themeColourPath: home + "/.local/state/omarchy/current/theme/keyboard.rgb"

  property var status: null
  property var fanCurves: null
  property string lastError: ""
  // Open panels and bar widgets that show live numbers. While any are
  // watching, sensors refresh every few seconds; otherwise rarely.
  property int watchers: 0
  property bool tookOver: false
  property bool startupDone: false
  // Values the user just set, shown until the next status read after the
  // action finishes, so controls don't flick back while it is in flight.
  property var optimistic: ({})

  property var settings: Model.defaultSettings()
  property bool settingsLoaded: false
  property string themeColour: ""
  // A room or page an IPC call asked the panel to open on: a room's key,
  // "settings" or "fans-curve". The panel takes it and clears it.
  property string requestedRoom: ""
  // GPU mode waiting on the panel's restart prompt, or "".
  property string gpuAsk: ""

  // Updates go through bin/plugin-update, the same as Batteries' and Server
  // Dashboard's; the System tab's About section and the banner read it.
  readonly property alias updater: updaterItem
  // Banners the user closed, by key, with the text they had; a new text shows again.
  property var dismissed: ({})

  readonly property string activeProfile: String(pick("profile", status && status.profile ? status.profile.active || "" : ""))
  readonly property bool kbdIdleArmed: settingsLoaded && settings.kbdIdle.enabled && settings.kbdIdle.timeout > 0
    && !(settings.kbdIdle.keepOnAc && !UPower.onBattery)

  // Battery saver holds its settings while on battery. lastSaverActive is
  // what the last applyPower saw (null until the first one after the shell
  // starts); saverSince is when that last changed.
  // In Integrated GPU mode it is on by itself (Model.saverOn).
  readonly property bool saverOn: settingsLoaded && Model.saverOn(settings, status ? status.gpu : null)
  readonly property bool saverActive: saverOn && UPower.onBattery
  // The charger as the power jobs here see it, for captions that describe them.
  readonly property bool onBattery: UPower.onBattery
  property var lastSaverActive: null
  property bool wifiHeld: false
  property real saverSince: 0
  // applyPower runs on a fresh status: a trigger asks for one and the reply
  // applies. force: the firmware may have reset the CPU limits since.
  property bool pendingApply: false
  property bool pendingForce: false
  property bool pendingRecheck: false
  property int refreshRetries: 0
  property bool pendingRefreshCheck: false

  // ---------------------------------------------------------------- state

  function pick(key, actual) {
    return optimistic.hasOwnProperty(key) ? optimistic[key] : actual
  }

  function setOptimistic(key, value) {
    var next = Object.assign({}, optimistic)
    next[key] = value
    optimistic = next
  }

  // A status read that started before an action finished can land after
  // it, holding the old state. Each finished action bumps actionSeq; a read
  // remembers the seq it started at, and only a read that started after
  // the last action may clear the optimistic picks. Without this the mode
  // pick and the bar icon flicked back for a poll (3 s open, 20 s closed).
  property int actionSeq: 0
  property int readSeq: 0
  property bool rereadWanted: false

  function refresh() {
    if (statusProc.running) return
    readSeq = actionSeq
    statusProc.running = true
  }

  function refreshFans() {
    if (!fansProc.running) fansProc.running = true
  }

  function withActive() {
    if (!status) return status
    var copy = JSON.parse(JSON.stringify(status))
    copy.profile.active = activeProfile
    return copy
  }

  function applyStatus(text) {
    var next = Model.parseStatus(text)
    if (!next) {
      // What the backend said is in the log (statusProc's stderr).
      lastError = "Couldn't read the laptop"
      return
    }
    var helperWas = status && status.power ? status.power.helper : ""
    // Cool, warm and hot, held against the last read (Model.heatLevels).
    next.heat = Model.heatLevels(next.temps, status ? status.heat : null)
    status = next
    if (readSeq === actionSeq && !actionProc.running && actionQueue.length === 0) optimistic = ({})
    // The helper just got set up: put the limit and Wi-Fi in place.
    if (helperWas && helperWas !== "ok" && next.power && next.power.helper === "ok") schedulePower(true)
    // Omarchy remembers a profile for AC and one for battery and applies it
    // on plug/unplug. asusd does the same from its own memory, so the two
    // race. Let Omarchy own it.
    if (!tookOver && next.profile && next.profile.asusdAutoSwitch) {
      tookOver = true
      run(["takeover"])
    }
    if (!startupDone && settingsLoaded) startup()
    else if (startupDone) {
      if (pendingApply) {
        pendingApply = false
        var force = pendingForce, recheck = pendingRecheck
        pendingForce = pendingRecheck = false
        applyPower(force, recheck)
      }
      if (pendingRefreshCheck) {
        pendingRefreshCheck = false
        setRefreshTarget()
      }
      syncFromStatus()
    }
  }

  // Once per shell start (so once per login): put back what asusd and keyd
  // don't keep themselves.
  function startup() {
    startupDone = true
    run(["kbd", "idle-on"])
    var fn = settings.fnlock
    if (status.fnlock && status.fnlock.available && fn && (fn === "on") !== status.fnlock.on)
      run(["fnlock", fn])
    // ROG Deck shows only the firmware animations. If an image from an
    // earlier version or another tool switched them off, bring them back.
    var a = status.anime
    if (a && a.enabled && !a.builtinsEnabled) {
      var b = Model.animeBuiltins(a)
      run(["anime", "builtins", b.boot, b.awake, b.sleep, b.shutdown])
    }
    applyPower(true, false)
  }

  // Keep the saved Fn lock choice in step with Shift+Esc, and the panel
  // overdrive choice made on the charger, to put back after the battery.
  function syncFromStatus() {
    if (actionProc.running || actionQueue.length > 0) return
    if (status.fnlock && status.fnlock.available) {
      var now = status.fnlock.on ? "on" : "off"
      if (settings.fnlock !== now) saveSetting(["fnlock"], now)
    }
    var od = status.armoury ? status.armoury.panel_overdrive : null
    if (od && saverOn && !settings.saver.held && lastSaverActive === false && !pendingApply && Date.now() - saverSince > 15000
        && Number(od.value) !== settings.saver.overdriveAc)
      saveSetting(["saver", "overdriveAc"], Number(od.value))
    // Omarchy's udev rule resets Wi-Fi power save to off on unverified chips
    // whenever a power_supply change fires; put it back while Battery saver holds.
    var wifi = status.saver ? status.saver.wifi : null
    if (saverActive && settings.saver.enabled && settings.saver.wifi
        && status.power && status.power.helper === "ok" && wifi === false)
      run(["saver", "wifi", "on"])
    // hyprmoncfgd (or a manual hyprctl reload) reloads looknfeel.lua and puts
    // blur/shadows/animations back; re-apply while Battery saver holds them.
    if (saverActive && settings.saver.visuals && status.saver
        && status.saver.visuals && !status.saver.visualsOff)
      run(["saver", "visuals", "off"])
  }

  // ---------------------------------------------- battery saver, CPU limit

  // Ask for a fresh status and apply once it is in.
  function schedulePower(force, recheck) {
    if (force) pendingForce = true
    if (recheck) pendingRecheck = true
    pendingApply = true
    refresh()
  }

  // Put Battery saver's settings and Silent's CPU limit in place for the
  // current charger and mode. Every step compares with the status first, so
  // running it again changes nothing. recheck: the second look a few seconds
  // after a trigger, which writes the CPU limit again but schedules no more.
  function applyPower(force, recheck) {
    if (!settingsLoaded || !status) return
    var saver = settings.saver
    var active = saverActive
    // The marker outlives the shell and a restart: Integrated can hold the
    // saver and the next boot be Hybrid, where it is off and has to undo.
    var was = saver.held || lastSaverActive === true
    var lastWas = lastSaverActive
    var changed = lastWas !== active
    if (changed) {
      lastSaverActive = active
      saverSince = Date.now()
    }
    var od = status.armoury ? status.armoury.panel_overdrive : null
    var odNow = od ? Number(od.value) : null
    if (active && !was) {
      saveSetting(["saver", "overdriveAc"], Model.overdriveToRemember(odNow, saver.overdriveAc, lastWas === false))
      saveSetting(["saver", "held"], true)
      saver = settings.saver
    }
    // Overdrive follows the saver starting or stopping, so a switch flipped by
    // hand on battery stays until the next plug or unplug. For a few seconds
    // after, it is checked again: asusd puts its own saved overdrive back on
    // every plug and unplug. With the saver off it is left alone, except to
    // undo what it held when it was just switched off.
    var settling = Date.now() - saverSince < 15000
    if (settling && (active || was || saver.enabled)) {
      var plan = Model.saverOverdrive(active, od ? Number(pick("armoury.panel_overdrive", od.value)) : null, saver.overdriveAc)
      if (plan.remember !== undefined && plan.remember !== saver.overdriveAc) saveSetting(["saver", "overdriveAc"], plan.remember)
      if (plan.set !== null) setArmoury("panel_overdrive", plan.set)
    }
    // Wi-Fi power save only with Battery saver switched on by hand: some chips
    // drop the link with it, so Integrated never turns it on itself. Checked on
    // every apply (not only during settling) because udev power_supply events
    // can reset unverified radios back to off.
    var wifi = status.saver ? status.saver.wifi : null
    var wifiWant = active && saver.enabled
    if (saver.wifi && (saver.enabled || wifiHeld) && status.power && status.power.helper === "ok" && wifi !== null && wifi !== wifiWant)
      run(["saver", "wifi", wifiWant ? "on" : "off"])
    wifiHeld = wifiWant && saver.wifi
    // Panel power savings: power-profiles-daemon's own action waits for 50%
    // battery, so Battery saver sets the level itself while it holds.
    var screen = status.saver ? status.saver.screen : null
    var helperOk = !!status.power && status.power.helper === "ok"
    if (screen && screen.available && helperOk && (active || was || saver.enabled)) {
      var level = Model.screenLevel(active, saver)
      if (screen.level !== level || ((active || saver.enabled) && screen.ppd)) run(["saver", "screen", String(level)])
    }
    // Keyboard light and Hyprland visuals: each tracks its own saved AC state
    // on disk so turning off on battery and restoring on AC is idempotent and
    // respects manual keyboard changes while unplugged.
    var kbdHeld = !!(status.saver && status.saver.kbd)
    var kbdWant = active && saver.keyboard === true
    if (kbdWant && !kbdHeld) run(["saver", "kbd", "off"])
    else if (!kbdWant && kbdHeld) run(["saver", "kbd", "on"])
    var visualsHeld = !!(status.saver && status.saver.visuals)
    var visualsOff = !!(status.saver && status.saver.visualsOff)
    var visualsWant = active && saver.visuals === true
    if (visualsWant && (!visualsHeld || !visualsOff)) run(["saver", "visuals", "off"])
    else if (!visualsWant && visualsHeld) run(["saver", "visuals", "on"])
    // Off with no rate picked: 60 Hz was the saver's, so back to the top.
    var rates = status.display ? status.display.rates : null
    if (was && !active && !saverOn && !settings.refresh && rates && rates.length > 0 && status.display.refresh !== rates[rates.length - 1])
      run(["refresh", String(rates[rates.length - 1])])
    if (saver.held && Model.saverUndone(active, odNow, saver.overdriveAc, status.asusd === true)) saveSetting(["saver", "held"], false)
    if ((changed || force) && !recheck) {
      applyRefreshMode()
      powerRecheck.restart()
    }
    applyLimit(force || recheck)
    applySpeed()
  }

  // Full speed on the charger in Balanced. power-profiles-daemon writes its
  // own energy preference on every mode and charger change, which is why
  // this runs after those have settled; the plan compares with the status,
  // so a second run changes nothing. Handing back also runs with an outdated
  // helper: nothing can be held without one that knows the command.
  function applySpeed() {
    var helper = status && status.power ? status.power.helper : ""
    // Without a working helper the switch shows off, so plan as if it were:
    // a preference still held is handed back, as the caption says.
    var plan = Model.speedPlan(helper === "ok" ? settings : null, status && status.profile ? status.profile.active : "", !UPower.onBattery, status ? status.speed : null)
    if ((plan === "on" && helper === "ok") || (plan === "off" && (helper === "ok" || helper === "outdated"))) run(["speed", plan])
  }

  // Whether this CPU has an energy preference for full speed to set.
  readonly property bool speedCapable: !!status && !!status.speed && !!status.speed.epp

  // Silent's CPU limit. The firmware loads each mode's own limits on a mode
  // change or a plug/unplug and doesn't report them, so after those (force)
  // it is written again. The firmware only honours it while Silent runs a
  // custom fan curve; `power limit` switches that on, `power off` back.
  function applyLimit(force) {
    var power = status ? status.power : null
    if (!power || !power.supported || power.helper !== "ok") return
    var profile = status.profile ? status.profile.active : ""
    var watts = Model.powerLimitWatts(settings, profile, power)
    var triple = watts ? Model.pptTriple(watts, power.ranges) : null
    if (triple) {
      if (force || !Model.limitApplied(power.applied, triple, !UPower.onBattery)) run(["power", "limit", String(watts)])
    } else if (power.applied) {
      run(["power", "off"])
    }
  }

  function setSaver(on) {
    saveSetting(["saver", "enabled"], on)
    if (on) {
      ensureHelper()
    } else {
      // Off on battery with no rate picked: back to the top rate.
      var display = status ? status.display : null
      if (UPower.onBattery && !saverOn && !settings.refresh && display && display.rates.length > 0)
        run(["refresh", String(display.rates[display.rates.length - 1])])
    }
    applyRefreshMode()
    schedulePower(false)
  }

  function setSaverIntegrated(on) {
    saveSetting(["saver", "integrated"], on)
    applyRefreshMode()
    schedulePower(false)
  }

  function setScreenSaving(on) {
    saveSetting(["saver", "screen"], on)
    schedulePower(false)
  }

  function setSaverKeyboard(on) {
    saveSetting(["saver", "keyboard"], on)
    schedulePower(false)
  }

  function setSaverVisuals(on) {
    saveSetting(["saver", "visuals"], on)
    schedulePower(false)
  }

  function setPowerLimit(on, watts) {
    if (watts !== null && watts !== undefined) saveSetting(["powerLimit", "watts"], Math.round(watts))
    saveSetting(["powerLimit", "enabled"], on)
    if (on) ensureHelper()
    schedulePower(false)
  }

  function setFullSpeed(on) {
    saveSetting(["fullSpeed", "enabled"], on)
    if (on && speedCapable) ensureHelper(true)
    schedulePower(false)
    // And once more after: a status read while an earlier on or off was
    // still running would plan from the state before it landed.
    powerRecheck.restart()
  }

  // The first use installs the root helper; pkexec asks for the password.
  // Full speed needs no CPU limit table, so it sets the helper up on any model.
  function ensureHelper(anyModel) {
    var power = status ? status.power : null
    if (!power || !(power.supported || anyModel) || power.helper === "ok") return
    // One password prompt, however often the switch is clicked meanwhile.
    // It runs on its own: the prompt can wait minutes, and nothing else
    // should queue behind it.
    if (!setupProc.running) setupProc.running = true
  }

  // ------------------------------------------------------------- settings

  function saveSetting(path, value) {
    var next = JSON.parse(JSON.stringify(settings))
    var node = next
    for (var i = 0; i < path.length - 1; i++) {
      if (typeof node[path[i]] !== "object" || node[path[i]] === null) node[path[i]] = {}
      node = node[path[i]]
    }
    node[path[path.length - 1]] = value
    settings = next
    settingsSave.restart()
  }

  function loadSettings(raw) {
    if (settingsLoaded) return
    settings = Model.mergeSettings(raw)
    settingsLoaded = true
    if (!startupDone && status) startup()
  }

  // ------------------------------------------------------------- actions

  function run(args) {
    // Actions are short; queue rather than drop one that arrives mid-run.
    // A newer action of the same kind replaces a queued one
    // (Model.actionKind), so nothing runs stale.
    var kind = Model.actionKind(args)
    var queue = kind ? actionQueue.filter(function(a) { return Model.actionKind(a.slice(1)) !== kind }) : actionQueue.slice()
    queue.push([root.backend].concat(args))
    actionQueue = queue
    pumpActions()
  }

  property var actionQueue: []
  property var currentAction: []
  function pumpActions() {
    if (actionProc.running || actionQueue.length === 0) return
    currentAction = actionQueue.shift()
    actionProc.command = currentAction
    actionProc.running = true
  }

  function setProfile(name) {
    var key = Model.normalizeProfile(name)
    var known = Model.profileChoices(status).some(function(p) { return p.key === key })
    if (!known) return false
    if (key === activeProfile) return true
    setOptimistic("profile", key)
    run(["profile", key])
    var info = Model.profileInfo(key)
    osd(info.icon, info.label + " mode")
    return true
  }

  function stepProfile(delta) {
    var next = Model.steppedProfile(withActive(), delta)
    if (next) setProfile(next)
  }

  // Wraps around at the ends, for the ROG fan key.
  function cycleProfile() {
    var choices = Model.profileChoices(status)
    if (choices.length === 0) return
    var index = 0
    for (var i = 0; i < choices.length; i++) if (choices[i].key === activeProfile) index = i
    setProfile(choices[(index + 1) % choices.length].key)
  }

  function osd(icon, message) {
    Quickshell.execDetached(["omarchy-osd", "-i", icon, "-m", message])
  }

  // Keyboard -------------------------------------------------------------

  function setKbdBrightness(level) {
    setOptimistic("kbd.brightness", level)
    run(["kbd", "brightness", String(level)])
  }

  function toggleKbd() {
    if (!status || !status.keyboard) return
    var level = pick("kbd.brightness", status.keyboard.brightness)
    if (level > 0) {
      saveSetting(["kbdLastLevel"], level)
      setKbdBrightness(0)
    } else {
      setKbdBrightness(settings.kbdLastLevel || 2)
    }
  }

  // One field of the lighting effect changed; save and apply the whole thing.
  function setLighting(field, value) {
    if (field) saveSetting(["kbdLight", field], value)
    saveSetting(["kbdLight", "managed"], true)
    // A setting that only changes how colours are picked has nothing to
    // send on a white-only keyboard.
    if (field === "rgb" || ((field === "followTheme" || field === "colour" || field === "colour2") && !settings.kbdLight.rgb)) return
    applyLighting()
  }

  function applyLighting() {
    var light = settings.kbdLight
    var args = Model.auraArgs(light, root.themeColour)
    if (!args) return
    setOptimistic("kbd.mode", Model.auraEffectId(light.effect))
    run(["aura"].concat(args))
  }

  function cycleAura() {
    var supported = status && status.keyboard ? status.keyboard.modes || [] : []
    var next = Model.nextAuraEffect(settings.kbdLight.effect, supported, settings.kbdLight.rgb)
    if (!next) return
    setLighting("effect", next)
    osd("󰌌", Model.auraEffectLabel(next))
  }

  function setLedPower(slot, on) {
    var power = status && status.keyboard && status.keyboard.power
      ? Object.assign({}, status.keyboard.power) : { boot: true, awake: true, sleep: true, shutdown: true }
    power[slot] = on
    setOptimistic("kbd.power." + slot, on)
    run(["aura-power", power.boot ? "1" : "0", power.awake ? "1" : "0", power.sleep ? "1" : "0", power.shutdown ? "1" : "0"])
  }

  function setKbdIdle(field, value) {
    saveSetting(["kbdIdle", field], value)
  }

  // AniMe ----------------------------------------------------------------

  function setAnimeEnabled(on) {
    setOptimistic("anime.enabled", on)
    run(["anime", on ? "on" : "off"])
  }

  function setAnimeBrightness(level) {
    setOptimistic("anime.brightness", level)
    run(["anime", "brightness", String(level)])
  }

  function setAnimeOption(option, on) {
    setOptimistic("anime.option." + option, on)
    run(["anime", "option", option, on ? "on" : "off"])
  }

  // What shows while awake: "banner" or "logo".
  function setAnimeContent(content) {
    var choice = Model.ANIME_CONTENT.filter(function(c) { return c.value === content })[0]
    if (!choice) return
    setOptimistic("anime.awake", choice.builtin)
    setAnimeBuiltin("awake", choice.builtin)
  }

  function setAnimeBuiltin(slot, name) {
    var b = Model.animeBuiltins(status ? status.anime : null, slot, name)
    setOptimistic("anime." + slot, name)
    run(["anime", "builtins", b.boot, b.awake, b.sleep, b.shutdown])
  }

  // Battery, firmware, display, Fn lock ---------------------------------

  function setChargeLimit(limit) {
    setOptimistic("battery.limit", limit)
    run(["battery", "limit", String(limit)])
  }

  function chargeOnce() {
    run(["battery", "oneshot"])
    osd("󰂄", "Charging to 100% once")
  }

  function setArmoury(name, value) {
    setOptimistic("armoury." + name, value)
    run(["armoury", name, String(value)])
  }

  function setRefreshMode(mode) {
    saveSetting(["refresh"], mode)
    applyRefreshMode()
  }

  function applyRefreshMode() {
    refreshRetries = 0
    setRefreshTarget()
  }

  function setRefreshTarget() {
    var target = Model.refreshTarget(settings.refresh, status ? status.display : null, !UPower.onBattery, saverOn)
    if (!target || (status && status.display && status.display.refresh === target)) return
    setOptimistic("display.refresh", target)
    run(["refresh", String(target)])
    refreshVerify.restart()
  }

  function setFnlock(on) {
    saveSetting(["fnlock"], on ? "on" : "off")
    setOptimistic("fnlock", on)
    run(["fnlock", on ? "on" : "off"])
  }

  // GPU ------------------------------------------------------------------

  // Queue a GPU mode for the next boot. With `restart`, reboot once it is
  // queued; the panel asks before passing that. A switch that asks for the
  // password runs on its own, since the prompt can wait minutes, and shows
  // only once it went through: cancelled, nothing changed.
  function setGpuMode(mode, restart) {
    var args = ["gpu", "set", mode].concat(restart ? ["--restart"] : [])
    if (!Model.gpuNeedsRoot(status ? status.gpu : null, mode)) {
      setOptimistic("gpu.next", mode)
      run(args)
      return
    }
    if (gpuProc.running) return
    gpuProc.command = [backend].concat(args)
    gpuProc.running = true
  }

  // What the panel's prompt offered: the switch, or first what it needs.
  function confirmGpuMode(mode) {
    if (Model.gpuNeedsInstall(status ? status.gpu : null, mode)) run(["gpu", "install"])
    else setGpuMode(mode, true)
  }

  // A switch only takes hold on restart, so the panel asks first. Picking the
  // mode that is already running just cancels a pending switch.
  function askGpuMode(mode) {
    var gpu = status ? status.gpu : null
    if (!gpu || gpu.modes.indexOf(mode) === -1) return false
    if (mode === gpu.mode) setGpuMode(mode, false)
    else gpuAsk = mode
    return true
  }

  // Updates and banners --------------------------------------------------

  function checkUpdates() { updaterItem.checkNow() }
  function applyUpdate() { updaterItem.apply() }

  // The banners over every tab, most urgent first.
  readonly property var notices: {
    var list = []
    if (lastError) list.push({ key: "error", tone: "urgent", icon: "󰀦", text: lastError, dismissable: true })
    var gpu = status ? status.gpu : null
    var gpuNext = gpu ? String(pick("gpu.next", gpu.next)) : ""
    var gpuFailed = Model.gpuFailedNotice(gpu)
    if (gpuFailed) list.push(gpuFailed)
    var gpuNotice = Model.gpuNotice(gpu, gpuNext)
    if (gpuNotice) list.push(gpuNotice)
    var batteryGpu = Model.batteryGpuNotice(gpu, gpuNext, UPower.onBattery, settingsLoaded && settings.saver.enabled)
    if (batteryGpu) list.push(batteryGpu)
    // Full speed is on by default, so it only asks for a helper that is
    // already there and out of date, never for a first install. It needs no
    // CPU limit table, so it asks on any model.
    var power = status ? status.power : null
    var speedWants = settingsLoaded && settings.fullSpeed.enabled && speedCapable && !!power && power.helper === "outdated"
    var helper = Model.powerHelperNotice(power, settingsLoaded && (saverOn || settings.powerLimit.enabled || speedWants), speedWants)
    if (helper) list.push(helper)
    if (updaterItem.notice) list.push(updaterItem.notice)
    return list.filter(function(n) { return dismissed[n.key] !== n.text })
  }

  function dismissNotice(notice) {
    if (notice.key === "error") {
      lastError = ""
      return
    }
    var next = Object.assign({}, dismissed)
    next[notice.key] = notice.text
    dismissed = next
  }

  // Fans -----------------------------------------------------------------

  function setFanCustom(mode, on) {
    setOptimistic("fans." + mode, on)
    run(["fans", "custom", mode, on ? "on" : "off"])
  }

  function setFanCurve(mode, fan, points) {
    run(["fans", "set", mode, fan, Model.curveString(points)])
  }

  function setFanPreset(mode, preset) {
    run(["fans", "preset", mode, preset])
  }

  function resetFans(mode) {
    run(["fans", "reset", mode])
  }

  // ------------------------------------------------------------ processes

  Process {
    id: statusProc
    command: [root.backend, "status"]
    stdout: StdioCollector { waitForEnd: true; onStreamFinished: root.applyStatus(text) }
    stderr: StdioCollector { waitForEnd: true; onStreamFinished: if (text.trim()) console.warn("rog-deck status: " + text.trim()) }
    onExited: if (root.rereadWanted) { root.rereadWanted = false; root.refresh() }
  }

  Process {
    id: fansProc
    command: [root.backend, "fans"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var data = Model.parseStatus(text)
        if (data) root.fanCurves = data
      }
    }
  }

  // `power setup` and its pkexec password prompt. The power actions wait
  // for the helper anyway (they check `helper === "ok"`), and the status
  // read after it applies them.
  Process {
    id: setupProc
    command: [root.backend, "power", "setup"]
    stderr: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var message = text.trim()
        if (message) {
          root.lastError = message.replace(/^rog-deck: /, "")
          console.warn("rog-deck: " + message)
          errorClear.restart()
        }
      }
    }
    onExited: root.refresh()
  }

  // A GPU switch that turns Cardwire on or off, with its password prompt.
  Process {
    id: gpuProc
    stderr: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var message = text.trim()
        if (message) {
          root.lastError = message.replace(/^rog-deck: /, "")
          console.warn("rog-deck: " + message)
          errorClear.restart()
        }
      }
    }
    onExited: root.refresh()
  }

  Process {
    id: actionProc
    stderr: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var message = text.trim()
        if (message) {
          root.lastError = message.replace(/^rog-deck: /, "")
          console.warn("rog-deck: " + message)
          errorClear.restart()
        }
      }
    }
    onExited: function(code) {
      root.actionSeq++
      if (code !== 0) root.optimistic = ({})
      if (root.currentAction[1] === "fans") root.refreshFans()
      // A read already running started before this action landed: read
      // again once it is in.
      if (statusProc.running) root.rereadWanted = true
      else root.refresh()
      root.pumpActions()
    }
  }

  Process {
    id: mkdirProc
    command: ["mkdir", "-p", root.configDir]
    running: true
    onExited: settingsFile.reload()
  }

  FileView {
    id: settingsFile
    path: root.settingsPath
    watchChanges: false
    atomicWrites: true
    printErrors: false
    blockLoading: false
    onLoaded: root.loadSettings(text())
    onLoadFailed: root.loadSettings("")
  }

  Timer {
    id: settingsSave
    interval: 300
    onTriggered: settingsFile.setText(JSON.stringify(root.settings, null, 2) + "\n")
  }

  // Omarchy's theme switcher sets the keyboard to the theme colour as a
  // static effect. Follow the new colour, and put a non-static effect back.
  FileView {
    id: themeColourFile
    path: root.themeColourPath
    watchChanges: true
    printErrors: false
    onLoaded: {
      var colour = Model.cleanHex(text())
      var changed = root.themeColour !== "" && colour !== root.themeColour
      root.themeColour = colour
      if (changed && root.settings.kbdLight.managed) themeReapply.restart()
    }
    onFileChanged: reload()
  }

  Updater {
    id: updaterItem
    pluginDir: String(Qt.resolvedUrl(".")).replace(/^file:\/\//, "").replace(/\/$/, "")
    autoCheck: root.settingsLoaded && root.settings.updates.autoCheck
  }

  Timer {
    id: themeReapply
    interval: 1500
    onTriggered: root.applyLighting()
  }

  Timer {
    id: errorClear
    interval: 15000
    onTriggered: root.lastError = ""
  }

  Timer {
    interval: root.watchers > 0 ? 3000 : 20000
    running: true
    repeat: true
    triggeredOnStart: true
    onTriggered: root.refresh()
  }

  // Keyboard auto-off. Inhibitors (a playing video) are ignored on purpose:
  // they keep the screen awake, not the keyboard light.
  IdleMonitor {
    id: kbdIdle
    enabled: root.kbdIdleArmed
    timeout: Math.max(5, root.settings.kbdIdle.timeout)
    respectInhibitors: false
    onIsIdleChanged: {
      if (isIdle) root.run(["kbd", "idle-off", root.settings.kbdIdle.dimOnly ? "1" : "0"])
      else root.run(["kbd", "idle-on"])
    }
  }

  onKbdIdleArmedChanged: if (!kbdIdleArmed && startupDone) run(["kbd", "idle-on"])

  // Omarchy switches the mode when the charger changes and asusd puts its
  // saved overdrive back; let both land, then apply Battery saver, the
  // refresh rate and the CPU limit on top. A mode change from anywhere (the
  // panel, Fn+F5, Omarchy) re-applies the limit the same way.
  Connections {
    target: UPower
    function onOnBatteryChanged() { powerSettle.restart() }
  }

  Connections {
    target: PowerProfiles
    function onProfileChanged() { powerSettle.restart() }
  }

  Timer {
    id: powerSettle
    interval: 2000
    onTriggered: root.schedulePower(true)
  }

  // Once more a few seconds after, for whatever landed late.
  Timer {
    id: powerRecheck
    interval: 6000
    onTriggered: root.schedulePower(false, true)
  }

  // hyprmoncfgd may still put its saved rate back after a switch; try once more.
  Timer {
    id: refreshVerify
    interval: 8000
    onTriggered: {
      if (root.refreshRetries >= 1) return
      root.refreshRetries++
      root.pendingRefreshCheck = true
      root.refresh()
    }
  }

  // Waking from sleep shows as a long gap between ticks; the firmware may
  // have put its own limits back, so apply again.
  Timer {
    property real last: Date.now()
    interval: 5000
    running: true
    repeat: true
    onTriggered: {
      var now = Date.now()
      if (now - last > 30000 && root.startupDone) powerSettle.restart()
      last = now
    }
  }

  IpcHandler {
    target: "io.github.t3lluz.rog-deck"

    function status(): string { return JSON.stringify(root.withActive()) }
    function refresh(): string { root.refresh(); return "ok" }
    function version(): string { return root.status && root.status.version ? root.status.version : "unknown" }
    function checkUpdates(): string { root.checkUpdates(); return "ok" }
    function update(): string {
      if (!updaterItem.available) return "up to date"
      root.applyUpdate()
      return "updating"
    }
    function profile(name: string): string { return root.setProfile(name) ? "ok" : "unknown" }
    function nextProfile(): string { root.stepProfile(1); return "ok" }
    function prevProfile(): string { root.stepProfile(-1); return "ok" }
    function cycleProfile(): string { root.cycleProfile(); return "ok" }
    function cycleAura(): string { root.cycleAura(); return "ok" }
    function toggleKeyboard(): string { root.toggleKbd(); return "ok" }
    function fnlock(state: string): string {
      if (state === "toggle") root.setFnlock(!(root.status && root.status.fnlock && root.status.fnlock.on))
      else if (state === "on" || state === "off") root.setFnlock(state === "on")
      else return "unknown"
      return "ok"
    }
    // Battery saver: on, off or toggle.
    function saver(state: string): string {
      if (!root.settingsLoaded) return "not ready"
      if (state === "toggle") root.setSaver(!root.settings.saver.enabled)
      else if (state === "on" || state === "off") root.setSaver(state === "on")
      else return "unknown"
      return "ok"
    }
    // Full speed on the charger: on, off or toggle.
    function fullSpeed(state: string): string {
      if (!root.settingsLoaded) return "not ready"
      if (state === "toggle") root.setFullSpeed(!root.settings.fullSpeed.enabled)
      else if (state === "on" || state === "off") root.setFullSpeed(state === "on")
      else return "unknown"
      return "ok"
    }
    function anime(state: string): string {
      if (state === "toggle") root.setAnimeEnabled(!(root.status && root.status.anime && root.status.anime.enabled))
      else if (state === "on" || state === "off") root.setAnimeEnabled(state === "on")
      else return "unknown"
      return "ok"
    }
    function toggle(): void { if (root.shell) root.shell.toggle(root.pluginId, "{}") }
    function open(): void { if (root.shell) root.shell.summon(root.pluginId, "{}") }
    // Open the panel with a room open (power, battery, fans, display,
    // graphics, keyboard, anime), or on settings or the fan curves. The old
    // tab names still work: main, lighting, system.
    function openTab(name: string): string {
      var key = Model.roomForTab(name)
      if (key === null) return "unknown"
      root.requestedRoom = key
      if (root.shell) root.shell.summon(root.pluginId, "{}")
      return "ok"
    }
    // Switch GPU mode: integrated, hybrid or dedicated. Opens the panel to
    // confirm the restart when one is needed.
    function gpu(mode: string): string {
      if (!root.askGpuMode(mode)) return "unknown"
      if (root.gpuAsk === "") return "ok"
      root.requestedRoom = "graphics"
      if (root.shell) root.shell.summon(root.pluginId, "{}")
      return "ok"
    }
  }
}
