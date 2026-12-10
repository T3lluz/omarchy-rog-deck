import QtQuick
import qs.Commons
import "../Model.js" as Model

// The graphics room opened: Hybrid and Dedicated (the firmware MUX), one
// click each (a switch restarts the laptop, after a prompt), and the bar
// switches. Integrated is Omarchy's menu's, so it is never offered here.
Column {
  id: drawer

  required property var host
  readonly property var service: host.service
  readonly property var status: host.status
  readonly property var gpu: status && status.gpu ? status.gpu : null
  readonly property string next: gpu && service ? String(service.pick("gpu.next", gpu.next)) : ""
  readonly property bool pending: !!gpu && next !== gpu.mode
  readonly property color tone: host.toneOf("graphics")

  width: parent ? parent.width : 0
  spacing: Style.space(10)

  ChoiceRow {
    host: drawer.host
    visible: !!drawer.gpu && drawer.gpu.modes.length > 0
    tone: drawer.tone
    options: Model.gpuModes(drawer.gpu).map(function(m) { return { value: m.value, label: m.label, pixel: m.pixel, hint: m.hint } })
    value: drawer.next
    onPicked: function(v) { drawer.host.askGpuMode(v) }
  }

  Caption {
    width: parent.width
    visible: !!drawer.gpu
    text: {
      if (!drawer.gpu) return ""
      if (drawer.gpu.modes.length === 0) {
        if (drawer.gpu.mode === "integrated" || drawer.next === "integrated")
          return "Integrated mode comes from the Omarchy menu (Trigger, Hardware). Switch back to Hybrid there to pick Dedicated here."
        return Model.gpuModeInfo(drawer.gpu.mode).hint + "."
      }
      if (drawer.pending) return "Starts in " + Model.gpuModeInfo(drawer.next).label + " mode after the next restart. Pick " + Model.gpuModeInfo(drawer.gpu.mode).label + " to cancel."
      return Model.gpuModeInfo(drawer.next).hint + ". Switching restarts the laptop."
    }
    foreground: drawer.host.fg
    fontFamily: drawer.host.fontFamily
  }

  RoomPicks {
    host: drawer.host
    tone: drawer.tone
    stats: ["dgpu", "gpuTemp"]
  }
}
