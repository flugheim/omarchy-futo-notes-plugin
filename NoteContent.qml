import QtQuick
import QtQuick.Controls
import qs.Commons
import qs.Commons as Commons

// Renders parsed note blocks: plain text paragraphs plus checklists.
// Shared by the note detail view and the editor's preview so both look the
// same, and so checkbox rendering only has to live in one place.
Column {
  id: root

  property var blocks: []
  property color foreground: Commons.Color.foreground
  property string fontFamily: Style.font.family
  // Detail view toggles tasks; the editor preview only shows them.
  property bool interactive: true

  signal taskToggled(int blockIndex, int itemIndex)

  width: parent ? parent.width : implicitWidth
  spacing: Style.space(8)

  Repeater {
    model: root.blocks
    delegate: Column {
      id: blockDelegate
      required property var modelData
      required property int index

      width: root.width
      spacing: Style.space(8)

      Text {
        visible: blockDelegate.modelData.type === "text"
        text: blockDelegate.modelData.type === "text" ? blockDelegate.modelData.text : ""
        textFormat: Text.PlainText
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.body
        lineHeight: 1.25
        wrapMode: Text.WordWrap
        width: parent.width
      }

      Text {
        visible: blockDelegate.modelData.type === "truncated"
        text: "… and " + (blockDelegate.modelData.omitted || "many")
              + " more line(s) — this note is too large to fully display."
        textFormat: Text.PlainText
        color: Qt.darker(root.foreground, 1.5)
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        wrapMode: Text.WordWrap
        width: parent.width
      }

      Column {
        visible: blockDelegate.modelData.type === "tasks"
        width: parent.width
        spacing: Style.space(4)

        Repeater {
          model: blockDelegate.modelData.type === "tasks" ? blockDelegate.modelData.items : []
          delegate: Row {
            id: taskRow
            required property var modelData
            required property int index

            spacing: Style.space(8)
            width: parent.width

            CheckBox {
              checked: taskRow.modelData.checked
              enabled: root.interactive
              width: Style.space(24)
              height: Style.space(24)
              Accessible.name: taskRow.modelData.text
              onToggled: {
                if (root.interactive && checked !== taskRow.modelData.checked)
                  root.taskToggled(blockDelegate.index, taskRow.index)
              }
            }

            Text {
              text: taskRow.modelData.text
              textFormat: Text.PlainText
              color: taskRow.modelData.checked
                ? Qt.darker(root.foreground, 1.8)
                : root.foreground
              font.family: root.fontFamily
              font.pixelSize: Style.font.body
              wrapMode: Text.WordWrap
              width: parent.width - Style.space(32)
            }
          }
        }
      }
    }
  }
}
