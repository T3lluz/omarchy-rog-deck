import QtQuick
import qs.Commons
import "../Model.js" as Model

// The graphics room opened: what the GPU mode does, where to switch it
// (Omarchy's menu owns that), and the bar switches.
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

  Caption {
    width: parent.width
    visible: !!drawer.gpu
    text: {
      if (!drawer.gpu) return ""
      var line = drawer.pending
        ? "Starts in " + Model.gpuModeInfo(drawer.next).label + " mode after the next restart."
        : Model.gpuModeInfo(drawer.gpu.mode).hint + "."
      return line + " Switch GPU modes from the Omarchy menu: Trigger, Hardware."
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
