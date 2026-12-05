import QtQuick
import QtQuick.Controls
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui

Panel {
  id: root
  moduleName: "futo-notes"
  ipcTarget: "futo-notes"
  manageIpc: false

  property var anchorItem: null
  property bool openedFromHotkey: false
  property var hostWidget: null

  readonly property var barIdentity: hostWidget || root

  // ---------------------------------------------------------------- paths
  readonly property string home: Quickshell.env("HOME")
  readonly property string settingsPath: home + "/.local/state/omarchy/settings/futo-notes.json"
  // Resolved next to this file, so the panel works no matter what the plugin
  // directory is called (id-based installs, local checkouts, …).
  readonly property string scriptPath:
    decodeURIComponent(String(Qt.resolvedUrl("futo-notes-sync.py")).replace(/^file:\/\//, ""))
  readonly property string pasteScriptPath:
    decodeURIComponent(String(Qt.resolvedUrl("futo-notes-paste.py")).replace(/^file:\/\//, ""))

  // ---------------------------------------------------------------- state
  property var settings: ({})
  property var notes: []
  property bool loading: false
  property bool savingPassword: false
  property bool editorSaving: false
  property string errorMessage: ""
  property string statusMessage: ""
  property bool showSettings: false
  // Set while a checkbox toggle saves, so the result does not leave the note.
  property bool skipRefresh: false

  // Editor (popup) state
  property bool editorOpen: false
  property var editingNote: null   // null = new note
  property string editorPath: ""
  property string editorContent: ""
  // True when the loaded editor content was cut off because the note is
  // larger than the editor bound. Saving is disabled in that case.
  property bool editorContentTruncated: false
  property string editorError: ""
  property bool editorPreview: false
  // Parsed only while the preview is shown, so typing stays cheap.
  readonly property var editorBlocks:
    root.editorPreview ? root.parseContentBlocks(root.editorContent) : []

  // Delete is a two-click action so a stray click cannot lose a note.
  property bool confirmDelete: false

  // Detail view state
  property var selectedNote: null
  property var contentBlocks: []

  onSelectedNoteChanged: {
    root.confirmDelete = false
    if (root.selectedNote) {
      root.loadContentBlocks()
    } else {
      root.contentBlocks = []
    }
  }

  // Settings form buffers
  property string formUrl: ""
  property string formPassword: ""
  property bool passwordStored: false

  readonly property bool configured: !!(settings.serverUrl && String(settings.serverUrl).length > 0)

  // Single source of truth for which section the panel shows.
  readonly property string view: {
    if (editorOpen) return "editor"
    if (selectedNote !== null) return "detail"
    if (showSettings || !configured) return "settings"
    return "list"
  }

  // ---------------------------------------------------------------- lifecycle
  Component.onCompleted: {
    ensureDir.running = true
    loadSettings()
    if (!configured) showSettings = true
  }

  function loadSettings() {
    var s = ({})
    try { s = JSON.parse(settingsFile.text() || "{}") } catch (e) { s = ({}) }
    settings = s
    formUrl = s.serverUrl || ""
    
    // Try to load password from keyring if server URL is configured
    if (configured && formUrl && formUrl.length > 0) {
      Qt.callLater(function() {
        keyringEpoch = root.syncEpoch
        keyringLookup.running = true
      })
    }

    if (!configured) showSettings = true
  }

  function persistSettings() {
    settingsFile.setText(JSON.stringify(root.settings, null, 2))
    if (hostWidget) hostWidget.settings = root.settings
  }

  function open() {
    openedFromHotkey = false
    setCenterHoverRevealSuppressed(false)
    root.controller.show()
    if (configured && notes.length === 0 && !loading) refresh()
  }

  function openFromHotkey() {
    openedFromHotkey = true
    root.controller.show()
    if (configured && notes.length === 0 && !loading) refresh()
    Qt.callLater(function() { if (root.opened) setCenterHoverRevealSuppressed(true) })
  }

  function close() {
    setCenterHoverRevealSuppressed(false)
    root.controller.hide()
  }

  function toggle() { if (root.opened) root.close(); else root.openFromHotkey() }

  function switchPanel(direction) {
    if (root.bar && typeof root.bar.switchPanelFrom === "function")
      return root.bar.switchPanelFrom(root.barIdentity, direction)
    return false
  }

  function setCenterHoverRevealSuppressed(value) {
    if (root.bar && typeof root.bar.setCenterHoverRevealSuppressed === "function")
      root.bar.setCenterHoverRevealSuppressed(value)
    else if (root.bar && "centerHoverRevealSuppressed" in root.bar)
      root.bar.centerHoverRevealSuppressed = value
  }

  // ---------------------------------------------------------------- editor actions
  function newNote() {
    editorGeneration += 1
    editingNote = null
    editorPath = uniqueUntitledPath()
    editorContent = ""
    editorContentTruncated = false
    editorError = ""
    editorPreview = false
    confirmDelete = false
    editorOpen = true
  }

  // "Untitled.md", "Untitled 2.md", … so two new notes never collide.
  function uniqueUntitledPath() {
    var taken = ({})
    for (var i = 0; i < root.notes.length; i++) taken[root.notes[i].path] = true
    if (!taken["Untitled.md"]) return "Untitled.md"
    for (var n = 2; n < 1000; n++) {
      var candidate = "Untitled " + n + ".md"
      if (!taken[candidate]) return candidate
    }
    return "Untitled.md"
  }

  // Bound the amount of note text loaded into the editor. A huge note must
  // not stall the shell when the editor's TextArea receives it, so the
  // editor only ever loads the bounded part of the content.
  function boundEditorText(content) {
    var text = String(content || "")
    var parts = []
    var total = 0
    var start = 0
    var truncated = false
    while (start < text.length) {
      if (parts.length >= root.maxRenderedItems || total >= root.maxRenderedChars) {
        truncated = true
        break
      }
      var nl = text.indexOf("\n", start)
      if (nl === -1 || nl >= text.length) {
        // Last line without a trailing newline.
        var rest = text.slice(start)
        if (rest.length > root.maxRenderedLineChars
            || total + rest.length > root.maxRenderedChars) {
          truncated = true
          break
        }
        parts.push(rest)
        break
      }
      var line = text.slice(start, nl)
      if (line.length > root.maxRenderedLineChars
          || total + line.length + 1 > root.maxRenderedChars) {
        truncated = true
        break
      }
      parts.push(line)
      total += line.length + 1
      start = nl + 1
    }
    if (!truncated) return { text: text, truncated: false }
    return { text: parts.join("\n"), truncated: true }
  }

  function editNote(note) {
    editorGeneration += 1
    editingNote = note
    editorPath = note.path || ""
    // Only load the bounded part of a huge note; saving is disabled when
    // the load was cut off.
    var bounded = root.boundEditorText(note.content || "")
    editorContent = bounded.text
    editorContentTruncated = bounded.truncated
    editorError = bounded.truncated
      ? "Note is too large: only the first part is loaded. Save is disabled."
      : ""
    editorPreview = false
    confirmDelete = false
    editorOpen = true
  }

  function closeEditor() {
    editorGeneration += 1
    editorOpen = false
    editingNote = null
    editorPath = ""
    editorContent = ""
    editorContentTruncated = false
    editorError = ""
    editorPreview = false
    confirmDelete = false
  }

  function saveNote() {
    // Never save a truncated load: the omitted lines would be lost.
    if (root.editorContentTruncated) {
      editorError = "Note is too large to edit in full; save is disabled."
      return
    }
    var path = String(editorPath || "").trim()
    if (!path) { editorError = "Give the note a name (e.g. Note.md)"; return }
    if (!path.toLowerCase().endsWith(".md")) path += ".md"

    editorError = ""
    editorSaving = true

    if (editingNote) {
      // update existing — server expects next version number
      runSync({
        action: "update",
        id: editingNote.id,
        version: Number(editingNote.version || 0) + 1,
        path: path,
        content: editorContent,
      })
    } else {
      // create new
      runSync({
        action: "create",
        path: path,
        content: editorContent,
      })
    }
  }

  function deleteNote() {
    // Works from both the editor and the note detail view.
    var note = editingNote || selectedNote
    if (!note) return
    editorError = ""
    editorSaving = true
    runSync({
      action: "delete",
      id: note.id,
      // The server wants the next version on deletes too.
      version: Number(note.version || 0) + 1,
    })
  }

  function requestDelete() {
    if (!root.confirmDelete) {
      root.confirmDelete = true
      confirmTimer.restart()
      return
    }
    confirmTimer.stop()
    root.confirmDelete = false
    root.deleteNote()
  }

  Timer {
    id: confirmTimer
    interval: 4000
    repeat: false
    onTriggered: root.confirmDelete = false
  }

  // ---------------------------------------------------------------- content blocks (checkbox support)

  // Bound how much of a synced note is parsed and rendered. A hostile or
  // merely huge note must not create a delegate for every line and stall or
  // exhaust the shared shell.
  readonly property int maxRenderedItems: 2000
  readonly property int maxRenderedChars: 262144
  readonly property int maxRenderedLineChars: 4096

  function hasTruncatedBlock(blocks) {
    for (var i = 0; i < blocks.length; i++)
      if (blocks[i].type === "truncated") return true
    return false
  }

  function parseContentBlocks(content) {
    // Accept -, * and + bullets and both [x] and [X]; a missing space before
    // the text still counts as a task.
    var TASK_RE = /^(\s*)[-*+] \[([ xX])\] ?(.*)$/
    var blocks = []
    var textLines = []
    var tasks = null

    function flushText() {
      if (textLines.length > 0) {
        var blockText = textLines.join("\n")
        // A block of only blank lines has nothing to show; skipping it keeps
        // empty notes from turning into a single newline.
        if (blockText.trim() !== "") blocks.push({ type: "text", text: blockText })
        textLines = []
      }
    }
    function flushTasks() {
      if (tasks && tasks.items.length > 0) blocks.push(tasks)
      tasks = null
    }

    // Bound both the amount scanned and the length of an individual line.
    // indexOf("\n") alone can traverse a multi-megabyte line, and counting
    // omitted lines after the item limit scans all remaining input.
    var text = String(content || "")
    var start = 0
    var processed = 0
    var truncated = false
    while (start < text.length && processed < root.maxRenderedItems
           && start < root.maxRenderedChars) {
      var lineEnd = start
      var scanEnd = Math.min(text.length,
                             start + root.maxRenderedLineChars,
                             root.maxRenderedChars)
      while (lineEnd < scanEnd && text.charCodeAt(lineEnd) !== 10) lineEnd++

      var hasNewline = lineEnd < text.length && text.charCodeAt(lineEnd) === 10
      var lineTooLong = !hasNewline && lineEnd < text.length
                        && lineEnd - start >= root.maxRenderedLineChars
      if (lineTooLong) {
        truncated = true
        break
      }

      var line = text.slice(start, lineEnd)
      if (line.length > 0 && line.charCodeAt(line.length - 1) === 13)
        line = line.slice(0, line.length - 1)  // strip a trailing \r (CRLF)
      var m = line.match(TASK_RE)
      if (m) {
        flushText()
        if (!tasks) tasks = { type: "tasks", items: [] }
        tasks.items.push({
          checked: m[2].toLowerCase() === "x",
          text: m[3],
          indent: m[1],
        })
      } else {
        flushTasks()
        textLines.push(line)
      }
      processed++
      start = hasNewline ? lineEnd + 1 : lineEnd
      if (!hasNewline) break
    }
    flushText()
    flushTasks()
    if (truncated || start < text.length)
      blocks.push({ type: "truncated" })
    return blocks
  }

  function serializeBlocks(blocks) {
    var out = []
    for (var i = 0; i < blocks.length; i++) {
      var b = blocks[i]
      if (b.type === "text") {
        out.push(b.text)
      } else if (b.type === "tasks") {
        for (var j = 0; j < b.items.length; j++) {
          var it = b.items[j]
          out.push(it.indent + "- " + (it.checked ? "[x]" : "[ ]") + " " + it.text)
        }
      }
    }
    if (out.length === 0) return ""
    return out.join("\n") + "\n"
  }

  // ---------------------------------------------------------------- editor formatting
  // Markdown stays the source of truth; these helpers only insert markup at
  // the cursor or around the selection, so notes stay readable everywhere.

  function insertLinePrefix(prefix) {
    var ta = editorTextArea
    var pos = ta.cursorPosition
    var start = ta.text.lastIndexOf("\n", pos - 1) + 1
    // Pressing the same button twice removes the prefix again.
    if (ta.text.slice(start, start + prefix.length) === prefix) {
      ta.remove(start, start + prefix.length)
      ta.cursorPosition = Math.max(start, pos - prefix.length)
    } else {
      ta.insert(start, prefix)
      ta.cursorPosition = pos + prefix.length
    }
    ta.forceActiveFocus()
  }

  function wrapSelection(marker) {
    var ta = editorTextArea
    var s = ta.selectionStart
    var e = ta.selectionEnd
    if (s === e) {
      ta.insert(ta.cursorPosition, marker + marker)
      ta.cursorPosition -= marker.length
    } else {
      var sel = ta.text.slice(s, e)
      ta.remove(s, e)
      ta.insert(s, marker + sel + marker)
      ta.select(s + marker.length, e + marker.length)
    }
    ta.forceActiveFocus()
  }

  function togglePreview() {
    root.editorPreview = !root.editorPreview
  }

  function loadContentBlocks() {
    if (!root.selectedNote) { root.contentBlocks = []; return }
    root.contentBlocks = parseContentBlocks(root.selectedNote.content || "")
  }

  function toggleTask(blockIdx, itemIdx) {
    // Never toggle a truncated note: serializing its partial blocks would
    // drop the omitted lines.
    if (root.hasTruncatedBlock(root.contentBlocks)) return
    if (!root.contentBlocks || blockIdx < 0 || blockIdx >= root.contentBlocks.length) return
    var b = root.contentBlocks[blockIdx]
    if (b.type !== "tasks" || itemIdx < 0 || itemIdx >= b.items.length) return
    var it = b.items[itemIdx]
    it.checked = !it.checked
    var newContent = serializeBlocks(root.contentBlocks)
    root.selectedNote.content = newContent
    // Auto-save after a short delay so rapid toggles batch into one call.
    saveTimer.restart()
  }

  Timer {
    id: saveTimer
    interval: 400
    repeat: false
    onTriggered: root.saveContentBlocks()
  }

  function saveContentBlocks() {
    if (!root.selectedNote) return
    if (root.hasTruncatedBlock(root.contentBlocks)) return
    root.editorSaving = true
    root.skipRefresh = true
    runSync({
      action: "update",
      id: root.selectedNote.id,
      version: Number(root.selectedNote.version || 0) + 1,
      path: root.selectedNote.path,
      content: root.selectedNote.content,
    })
  }

  // ---------------------------------------------------------------- sync
  property string pendingPayload: ""
  // A request that arrived while the helper was still running. The helper
  // handles exactly one request per run, so it has to wait for the next one.
  property var queuedPayload: null

  // A generation counter bumped on logout. Every in-flight request captures
  // the generation it started under; results that arrive after a later logout
  // are discarded instead of repopulating decrypted notes or state.
  property int syncEpoch: 0
  property int activeEpoch: 0
  property int activeTestEpoch: 0
  property int keyringEpoch: 0
  property int editorGeneration: 0
  property int pasteGeneration: 0

  function noteById(id) {
    if (root.selectedNote && root.selectedNote.id === id) return root.selectedNote
    if (root.editingNote && root.editingNote.id === id) return root.editingNote
    for (var i = 0; i < root.notes.length; i++) {
      if (root.notes[i].id === id) return root.notes[i]
    }
    return null
  }

  function runSync(payload) {
    if (logoutPending) return
    // Every request needs the server URL; write actions don't repeat it.
    var request = Object.assign({}, payload)
    if (!request.serverUrl && root.settings.serverUrl)
      request.serverUrl = String(root.settings.serverUrl)
    // An update must name the note's next version. Resolve it when the
    // request is actually sent, not when it was queued, so a save that waits
    // behind another save still carries a valid number.
    if (request.action === "update") {
      var note = root.noteById(request.id)
      request.version = note
        ? Number(note.version || 0) + 1
        : Number(request.version || 1)
    }
    if (syncProc.running) {
      queuedPayload = request
      return
    }
    queuedPayload = null
    pendingPayload = JSON.stringify(request) + "\n"
    loading = true
    activeEpoch = root.syncEpoch
    syncProc.running = true
    syncDeadline.restart()
  }

  function runQueuedPayload() {
    if (syncProc.running || queuedPayload === null) return
    var payload = queuedPayload
    queuedPayload = null
    runSync(payload)
  }

  Timer {
    interval: 150
    repeat: false
    running: root.queuedPayload !== null && !syncProc.running
    onTriggered: root.runQueuedPayload()
  }

  function refresh() {
    if (logoutPending) return
    if (!configured) { showSettings = true; return }
    if (loading) return
    statusMessage = ""
    errorMessage = ""
    runSync({ serverUrl: root.settings.serverUrl })
  }

  function handleSyncResult(raw) {
    syncDeadline.stop()
    loading = false
    editorSaving = false
    if (activeEpoch !== root.syncEpoch) {
      // A logout happened while this request was in flight; drop the result.
      root.skipRefresh = false
      return
    }
    var res = ({})
    try { res = JSON.parse(String(raw || "").trim() || "{}") } catch (e) {
      errorMessage = "Unexpected response from the sync helper."
      return
    }
    if (res.ok) {
      if (res.notes) {
        // full sync (read)
        notes = res.notes || []
        editorOpen = false
        editingNote = null
        selectedNote = null
        errorMessage = ""
        settings = Object.assign({}, settings, {
          lastCount: notes.length,
          lastSync: Qt.formatTime(new Date(), "HH:mm"),
          lastError: ""
        })
        persistSettings()
      } else if (res.object) {
        // create / update succeeded
        editorOpen = false
        editingNote = null
        editorPath = ""
        editorContent = ""
        editorContentTruncated = false
        editorError = ""
        editorPreview = false
        errorMessage = ""
        statusMessage = "Saved."
        // Keep the in-memory version in step with the server. Without this the
        // next checkbox toggle would resend version + 1 and hit a 409.
        var obj = res.object || {}
        var objVersion = Number(obj.version || 0)
        if (obj.id && objVersion > 0) {
          if (root.selectedNote && obj.id === root.selectedNote.id)
            root.selectedNote.version = objVersion
          for (var i = 0; i < root.notes.length; i++) {
            if (root.notes[i].id === obj.id) root.notes[i].version = objVersion
          }
        }
        if (!root.skipRefresh) {
          selectedNote = null
          refresh()
        }
        root.skipRefresh = false
      } else {
        // delete succeeded
        editorOpen = false
        editingNote = null
        selectedNote = null
        editorPath = ""
        editorContent = ""
        editorContentTruncated = false
        editorError = ""
        errorMessage = ""
        statusMessage = "Deleted."
        refresh()
      }
    } else {
      root.skipRefresh = false
      if (editorOpen) {
        editorError = res.error || "Saving failed."
        editorSaving = false
      } else {
        errorMessage = res.error || "Sync failed."
        if (String(errorMessage).indexOf("No password saved") !== -1) passwordStored = false
        settings = Object.assign({}, settings, { lastError: errorMessage })
        persistSettings()
      }
      // A version conflict means our copy is stale: pull a fresh snapshot
      // instead of leaving the note in an unsavable state.
      if (String(res.error || "").indexOf("version conflict") !== -1) root.refresh()
    }
  }

  // ---------------------------------------------------------------- settings actions
  function connectAndSync() {
    if (logoutPending) return
    var url = String(formUrl || "").trim().replace(/\/+$/, "")
    if (!url) { errorMessage = "Enter the sync server URL."; return }
    if (!formPassword && !passwordStored) { errorMessage = "Enter the sync password."; return }

    errorMessage = ""
    statusMessage = ""
    savingPassword = true
    settings = Object.assign({}, settings, { serverUrl: url })
    persistSettings()
    var payload = { serverUrl: url }
    if (formPassword) {
      payload.password = formPassword
      payload.savePassword = true
      passwordStored = true
    }
    runSync(payload)
  }

  property string testPayload: ""

  // Process to lookup password from keyring when panel loads. Only asks the
  // helper whether a password is stored — it must not run a full sync.
  Process {
    id: keyringLookup
    command: ["python3", root.scriptPath]
    stdinEnabled: true
    onStarted: write(JSON.stringify({
      action: "keyring-check",
      serverUrl: root.formUrl,
    }) + "\n")
    stdout: StdioCollector { waitForEnd: true
      onStreamFinished: {
        if (keyringEpoch !== root.syncEpoch) return
        var res = ({})
        try { res = JSON.parse(String(text || "").trim() || "{}") } catch (e) {}
        root.passwordStored = res.ok === true
      }
    }
    stderr: StdioCollector { waitForEnd: true }
  }

  function testConnection() {
    if (logoutPending) return
    var url = String(formUrl || "").trim().replace(/\/+$/, "")
    if (!url) { errorMessage = "Enter the sync server URL."; return }
    if (!formPassword && !passwordStored) { errorMessage = "Enter the sync password."; return }

    errorMessage = ""
    statusMessage = "Testing…"
    loading = true
    testPayload = JSON.stringify({ serverUrl: url, password: formPassword, action: "test" }) + "\n"
    activeTestEpoch = root.syncEpoch
    testProc.running = true
    testDeadline.restart()
  }

  // Logout is asynchronous: it waits for the helper to confirm that both the
  // stored password and the session token are gone before clearing the
  // signed-in state. If the helper fails, the panel stays signed in and shows
  // the error instead of pretending the logout succeeded.
  property bool logoutPending: false

  function logout() {
    if (logoutPending) return
    logoutPending = true
    queuedPayload = null
    errorMessage = ""
    statusMessage = "Logging out…"
    logoutProc.running = true
  }

  function finishLogout(ok, error) {
    if (!logoutPending) return
    logoutPending = false
    statusMessage = ""
    if (!ok) {
      errorMessage = error || "Logout failed — the stored password or session could not be cleared."
      return
    }
    // Invalidate any in-flight or queued work now that the session is gone.
    syncEpoch += 1
    queuedPayload = null
    pendingPayload = ""
    syncDeadline.stop()
    testDeadline.stop()
    loading = false
    editorSaving = false
    savingPassword = false

    settings = ({})
    notes = []
    editorOpen = false
    editingNote = null
    editorPath = ""
    editorContent = ""
    editorContentTruncated = false
    editorPreview = false
    confirmDelete = false
    formUrl = ""
    formPassword = ""
    passwordStored = false
    errorMessage = ""
    persistSettings()
    showSettings = true
  }

  // ---------------------------------------------------------------- processes
  Process {
    id: ensureDir
    command: ["mkdir", "-p", root.home + "/.local/state/omarchy/settings"]
  }

  FileView {
    id: settingsFile
    path: root.settingsPath
    blockLoading: true
    printErrors: false
  }

  // Main sync run (read or write). The helper reads exactly one line, so stdin
  // never has to be closed (Quickshell's Process cannot close it). `timeout`
  // guarantees the helper dies even if it hangs, since Quickshell's Process
  // has no kill/terminate method.
  Process {
    id: syncProc
    command: ["timeout", "-k", "5", "30", "python3", root.scriptPath]
    stdinEnabled: true
    onStarted: write(root.pendingPayload)
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.handleSyncResult(text)
    }
    stderr: StdioCollector { waitForEnd: true }
    onExited: function(code) {
      syncDeadline.stop()
      if (code !== 0) {
        root.loading = false
        root.editorSaving = false
        if (root.errorMessage === "" && root.editorError === "")
          root.errorMessage = "The sync helper exited with code " + code + "."
      }
    }
  }

  // Read clipboard data out of process with a byte cap and deadline, so Qt's
  // native TextArea paste path cannot block the shared shell.
  Process {
    id: pasteProc
    command: ["python3", root.pasteScriptPath]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        if (root.pasteGeneration !== root.editorGeneration
            || !root.editorOpen || root.editorPreview) return
        var result = ({})
        try { result = JSON.parse(String(text || "").trim() || "{}") } catch (e) {}
        if (result.ok !== true) {
          root.editorError = result.error || "Could not read clipboard text."
          return
        }
        var value = String(result.text || "")
        if (!value) return
        var start = editorTextArea.selectionStart
        var end = editorTextArea.selectionEnd
        if (start !== end) editorTextArea.remove(start, end)
        editorTextArea.insert(start, value)
        editorTextArea.cursorPosition = start + value.length
        root.editorError = ""
      }
    }
    stderr: StdioCollector { waitForEnd: true }
  }

  // A stuck helper (e.g. an absurd PBKDF2 count or a hanging server) must not
  // leave the panel waiting. The timer clears the busy state just before
  // `timeout` kills the helper.
  Timer {
    id: syncDeadline
    interval: 28000
    repeat: false
    onTriggered: {
      if (syncProc.running) {
        root.loading = false
        root.editorSaving = false
        if (root.errorMessage === "" && root.editorError === "")
          root.errorMessage = "The sync helper took too long and was stopped."
      }
    }
  }

  // Connection test (does not save anything).
  Process {
    id: testProc
    command: ["timeout", "-k", "5", "30", "python3", root.scriptPath]
    stdinEnabled: true
    onStarted: write(root.testPayload)
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        testDeadline.stop()
        root.loading = false
        if (activeTestEpoch !== root.syncEpoch) return
        var res = ({})
        try { res = JSON.parse(String(text || "").trim() || "{}") } catch (e) {}
        
        if (res.ok)
          root.statusMessage = "Connected — found " + (res.notes ? res.notes.length : 0) + " note(s)."
        else
          root.errorMessage = res.error || "Connection test failed."
      }
    }
    stderr: StdioCollector { waitForEnd: true }
    onExited: function(code) {
      testDeadline.stop()
      root.loading = false
    }
  }

  Timer {
    id: testDeadline
    interval: 28000
    repeat: false
    onTriggered: {
      if (testProc.running) {
        root.loading = false
        if (root.errorMessage === "")
          root.errorMessage = "The connection test took too long and was stopped."
      }
    }
  }

  // Clear the stored password, bump the persisted generation, and drop the
  // cached session token. The result is awaited before the panel logs out.
  // `timeout` guarantees the helper dies even on unexpected hangs, so the
  // panel can never wait forever.
  Process {
    id: logoutProc
    command: ["timeout", "-k", "5", "30", "python3", root.scriptPath]
    stdinEnabled: true
    onStarted: write('{"action": "logout"}\n')
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var res = ({})
        try { res = JSON.parse(String(text || "").trim() || "{}") } catch (e) {}
        root.finishLogout(res.ok === true, res.error || "")
      }
    }
    stderr: StdioCollector { waitForEnd: true }
    onExited: function(code) {
      // If the helper dies without a result, treat the logout as failed.
      if (root.logoutPending)
        root.finishLogout(false, "")
    }
  }

  ShellIpc {
    target: root.ipcTarget
    function open(): void { root.openFromHotkey() }
    function close(): void { root.close() }
    function show(): void { root.openFromHotkey() }
    function hide(): void { root.close() }
    function toggle(): void { root.toggle() }
    function refresh(): void { root.refresh() }
  }

  KeyboardPanel {
    id: panel
    anchorItem: root.anchorItem
    owner: root.barIdentity
    bar: root.bar
    open: root.opened
    centerOnBar: false
    focusTarget: panel.loadedContent
    contentWidth: panel.fittedContentWidth(Style.space(520))
    contentHeight: Style.space(500)

    content: PanelKeyCatcher {
      id: keyCatcher
      implicitHeight: col.implicitHeight
      anchors.fill: parent
      // PanelKeyCatcher grabs keys before the focused item. While a text
      // field or the editor owns the keyboard, let the keys through —
      // otherwise Space, Enter, arrows and "x" never reach the field.
      blocked: root.editorOpen || urlField.activeFocus || passwordField.activeFocus
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }

      Flickable {
        id: scroll
        anchors.fill: parent
        contentWidth: width
        contentHeight: col.implicitHeight
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        interactive: contentHeight > height

        Column {
          id: col
          width: scroll.width
          spacing: Style.space(16)

          // ---------------- Header ----------------
          Item {
            width: parent.width
            implicitHeight: Math.max(headerIcon.implicitHeight, headerLabels.implicitHeight, headerActions.implicitHeight)

            Text {
              id: headerIcon
              text: "󰠮"
              color: root.bar.foreground
              font.family: root.bar.fontFamily
              font.pixelSize: Style.font.displayLarge
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter
            }

            Column {
              id: headerLabels
              anchors.left: headerIcon.right
              anchors.leftMargin: Style.space(12)
              anchors.right: headerActions.left
              anchors.rightMargin: Style.space(8)
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(2)

              Text {
                text: "Futo Notes"
                color: root.bar.foreground
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.title
                font.bold: true
              }
              Text {
                width: parent.width
                elide: Text.ElideRight
                text: root.configured
                  ? String(root.settings.serverUrl).replace(/^https?:\/\//, "")
                  : "Not configured"
                textFormat: Text.PlainText
                color: Qt.darker(root.bar.foreground, 1.5)
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.bodySmall
              }
            }

            Row {
              id: headerActions
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(2)

              PanelActionButton {
                visible: root.configured && root.view !== "editor"
                iconText: "󰑐"
                tooltipText: "Refresh"
                foreground: root.bar.foreground
                fontFamily: root.bar.fontFamily
                onClicked: root.refresh()
              }
              PanelActionButton {
                visible: root.configured && root.view !== "editor"
                iconText: "󰐕"
                tooltipText: "New note"
                foreground: root.bar.foreground
                fontFamily: root.bar.fontFamily
                onClicked: root.newNote()
              }
              PanelActionButton {
                visible: root.configured && root.view !== "editor"
                iconText: root.view === "settings" ? "󰅖" : "󰒓"
                tooltipText: root.view === "settings" ? "Close settings" : "Settings"
                foreground: root.bar.foreground
                fontFamily: root.bar.fontFamily
                onClicked: {
                  if (root.view === "settings") root.showSettings = false
                  else root.showSettings = true
                }
              }
            }
          }

          // ---------------- Settings form ----------------
          Column {
            id: settingsCol
            visible: root.view === "settings"
            width: parent.width
            spacing: Style.space(12)

            Rectangle {
              width: parent.width
              height: Style.spacing.hairline
              color: root.bar.foreground
              opacity: 0.12
            }

            Text {
              text: root.configured ? "Settings" : "Set up Futo Notes sync"
              color: root.bar.foreground
              font.family: root.bar.fontFamily
              font.pixelSize: Style.font.body
              font.bold: true
            }

            Column {
              width: parent.width
              spacing: Style.space(6)
              Text {
                text: "Sync server URL"
                color: Qt.darker(root.bar.foreground, 1.3)
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.bodySmall
              }
              TextField {
                id: urlField
                width: parent.width
                text: root.formUrl
                placeholderText: "https://notes.example.com"
                foreground: root.bar.foreground
                onTextChanged: root.formUrl = text
              }
            }

            Column {
              width: parent.width
              spacing: Style.space(6)
              Text {
                text: "Sync password"
                color: Qt.darker(root.bar.foreground, 1.3)
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.bodySmall
              }
              TextField {
                id: passwordField
                width: parent.width
                text: root.formPassword
                placeholderText: "The password that decrypts your notes"
                foreground: root.bar.foreground
                password: true
                onTextChanged: root.formPassword = text
              }
              Text {
                visible: root.passwordStored && root.formPassword === ""
                text: "A password is already stored in the system keyring."
                color: "#a6e3a1"
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.caption
                wrapMode: Text.WordWrap
              }
              Text {
                text: "Stored in the system keyring (secret-tool), never in a file."
                color: Qt.darker(root.bar.foreground, 1.6)
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.caption
                wrapMode: Text.WordWrap
              }
            }

            Text {
              visible: root.errorMessage !== ""
              text: root.errorMessage
              textFormat: Text.PlainText
              color: Commons.Color.urgent
              font.family: root.bar.fontFamily
              font.pixelSize: Style.font.bodySmall
              wrapMode: Text.WordWrap
            }
            Text {
              visible: root.statusMessage !== ""
              text: root.statusMessage
              textFormat: Text.PlainText
              color: "#a6e3a1"
              font.family: root.bar.fontFamily
              font.pixelSize: Style.font.bodySmall
              wrapMode: Text.WordWrap
            }

            Item {
              width: parent.width
              height: Math.max(connectButton.implicitHeight, settingsActions.implicitHeight)

              Button {
                id: connectButton
                anchors.left: parent.left
                anchors.verticalCenter: parent.verticalCenter
                iconText: "󰓦"
                text: root.loading ? "Working…" : "Connect & sync"
                enabled: !root.loading && !root.savingPassword && !root.logoutPending
                foreground: root.bar.background
                background: Commons.Color.accent
                fontFamily: root.bar.fontFamily
                onClicked: root.connectAndSync()
              }

              Row {
                id: settingsActions
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                spacing: Style.space(2)

                PanelActionButton {
                  iconText: "󰖟"
                  tooltipText: "Test connection"
                  enabled: !root.loading && !root.logoutPending
                  foreground: root.bar.foreground
                  fontFamily: root.bar.fontFamily
                  onClicked: root.testConnection()
                }
                PanelActionButton {
                  visible: root.configured
                  iconText: "󰍃"
                  tooltipText: "Log out"
                  enabled: !root.loading && !root.logoutPending
                  foreground: root.bar.foreground
                  fontFamily: root.bar.fontFamily
                  onClicked: root.logout()
                }
              }
            }
          }

          // ---------------- Editor popup ----------------
          Column {
            id: editorCol
            visible: root.view === "editor"
            width: parent.width
            spacing: Style.space(12)

            Rectangle {
              width: parent.width
              height: Style.spacing.hairline
              color: root.bar.foreground
              opacity: 0.12
            }

            Item {
              width: parent.width
              height: Math.max(editorTitle.implicitHeight, editorActions.implicitHeight)

              Text {
                id: editorTitle
                anchors.left: parent.left
                anchors.verticalCenter: parent.verticalCenter
                text: root.editingNote ? "Edit note" : "New note"
                color: root.bar.foreground
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.body
                font.bold: true
              }

              Row {
                id: editorActions
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                spacing: Style.space(2)

                PanelActionButton {
                  iconText: "󰄬"
                  tooltipText: "Save"
                  hoverColor: Commons.Color.accent
                  enabled: !root.editorSaving
                  foreground: root.bar.foreground
                  fontFamily: root.bar.fontFamily
                  onClicked: root.saveNote()
                }
                PanelActionButton {
                  iconText: "󰅖"
                  tooltipText: "Cancel"
                  enabled: !root.editorSaving
                  foreground: root.bar.foreground
                  fontFamily: root.bar.fontFamily
                  onClicked: root.closeEditor()
                }
                PanelActionButton {
                  visible: root.editingNote !== null
                  iconText: "󰆴"
                  tooltipText: root.confirmDelete ? "Click again to delete" : "Delete note"
                  hoverColor: Commons.Color.urgent
                  enabled: !root.editorSaving
                  foreground: root.bar.foreground
                  fontFamily: root.bar.fontFamily
                  onClicked: root.requestDelete()
                }
              }
            }

            Text {
              visible: root.confirmDelete
              text: "Click delete again to confirm — this removes the note."
              color: Commons.Color.urgent
              font.family: root.bar.fontFamily
              font.pixelSize: Style.font.caption
              wrapMode: Text.WordWrap
              width: parent.width
            }

            Column {
              width: parent.width
              spacing: Style.space(6)
              Text {
                text: "Path (file name)"
                color: Qt.darker(root.bar.foreground, 1.3)
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.bodySmall
              }
              TextField {
                id: editorPathField
                width: parent.width
                text: root.editorPath
                placeholderText: "e.g. Notes/My note.md"
                foreground: root.bar.foreground
                onTextChanged: root.editorPath = text
              }
            }

            Column {
              width: parent.width
              spacing: Style.space(6)

              Text {
                text: "Content"
                color: Qt.darker(root.bar.foreground, 1.3)
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.bodySmall
              }

              Row {
                id: formatTools
                spacing: Style.space(2)

                PanelActionButton {
                  iconText: "☐"
                  tooltipText: "Task (- [ ])"
                  foreground: root.bar.foreground
                  fontFamily: root.bar.fontFamily
                  onClicked: root.insertLinePrefix("- [ ] ")
                }
                PanelActionButton {
                  iconText: "•"
                  tooltipText: "Bullet list"
                  foreground: root.bar.foreground
                  fontFamily: root.bar.fontFamily
                  onClicked: root.insertLinePrefix("- ")
                }
                PanelActionButton {
                  iconText: "1."
                  tooltipText: "Numbered list"
                  foreground: root.bar.foreground
                  fontFamily: root.bar.fontFamily
                  onClicked: root.insertLinePrefix("1. ")
                }
                PanelActionButton {
                  iconText: "#"
                  tooltipText: "Heading"
                  foreground: root.bar.foreground
                  fontFamily: root.bar.fontFamily
                  onClicked: root.insertLinePrefix("## ")
                }
                PanelActionButton {
                  iconText: "B"
                  tooltipText: "Bold"
                  foreground: root.bar.foreground
                  fontFamily: root.bar.fontFamily
                  onClicked: root.wrapSelection("**")
                }
                PanelActionButton {
                  iconText: "I"
                  tooltipText: "Italic"
                  foreground: root.bar.foreground
                  fontFamily: root.bar.fontFamily
                  onClicked: root.wrapSelection("*")
                }
                PanelActionButton {
                  id: previewButton
                  iconText: root.editorPreview ? "✎" : "☰"
                  tooltipText: root.editorPreview ? "Back to editing" : "Preview"
                  hoverColor: Commons.Color.accent
                  foreground: root.bar.foreground
                  fontFamily: root.bar.fontFamily
                  onClicked: root.togglePreview()
                }
              }

              TextArea {
                id: editorTextArea
                visible: !root.editorPreview
                width: parent.width
                height: Style.space(260)
                text: root.editorContent
                color: root.bar.foreground
                placeholderText: "Write in Markdown. Use - [ ] for a task."
                selectByMouse: true
                wrapMode: Text.Wrap
                onTextChanged: root.editorContent = text

                // Qt's TextInput reads the clipboard on the UI thread
                // (canPaste is recomputed from the clipboard when the
                // clipboard changes) unless it is read-only. Keep the
                // editor read-only while it does not have focus, so no
                // uninvited clipboard read happens; paste input still goes
                // through the bounded helper.
                readOnly: !activeFocus

                // Never let TextArea read arbitrary clipboard data natively.
                // The helper applies a byte cap and deadline off the UI thread.
                ContextMenu.menu: null

                Keys.priority: Keys.BeforeItem
                Keys.onEscapePressed: root.closeEditor()
                Keys.onPressed: function(event) {
                  if (event.matches(StandardKey.Paste)) {
                    event.accepted = true
                    if (!pasteProc.running) {
                      root.pasteGeneration = root.editorGeneration
                      pasteProc.running = true
                    }
                    return
                  }
                  // Ctrl+S saves, and Enter continues a checklist.
                  if ((event.modifiers & Qt.ControlModifier) && event.key === Qt.Key_S) {
                    root.saveNote()
                    event.accepted = true
                    return
                  }
                  if (event.key !== Qt.Key_Return && event.key !== Qt.Key_Enter) return

                  var pos = cursorPosition
                  var start = text.lastIndexOf("\n", pos - 1) + 1
                  var lineEnd = text.indexOf("\n", pos)
                  if (lineEnd === -1) lineEnd = text.length
                  var m = text.slice(start, lineEnd).match(/^(\s*)[-*+] \[[ xX]\] ?(.*)$/)
                  if (!m) return

                  event.accepted = true
                  if (m[2].trim() === "") {
                    // Empty task: leave the list instead of adding another one.
                    remove(start, lineEnd)
                    cursorPosition = start
                  } else {
                    var add = "\n" + m[1] + "- [ ] "
                    insert(lineEnd, add)
                    cursorPosition = lineEnd + add.length
                  }
                }

                MouseArea {
                  anchors.fill: parent
                  acceptedButtons: Qt.MiddleButton
                  z: 1
                  onPressed: function(mouse) { mouse.accepted = true }
                }
              }

              // Formatting preview: same renderer the detail view uses, so
              // checkboxes look exactly like they will after saving.
              NoteContent {
                visible: root.editorPreview
                width: parent.width
                blocks: root.editorBlocks
                interactive: false
                foreground: root.bar.foreground
                fontFamily: root.bar.fontFamily
              }

              Text {
                text: "Ctrl+S saves · Esc cancels · ☐ inserts - [ ]"
                color: Qt.darker(root.bar.foreground, 1.7)
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.caption
                wrapMode: Text.WordWrap
                width: parent.width
              }
            }

            Text {
              visible: root.editorError !== ""
              text: root.editorError
              textFormat: Text.PlainText
              color: Commons.Color.urgent
              font.family: root.bar.fontFamily
              font.pixelSize: Style.font.bodySmall
              wrapMode: Text.WordWrap
            }
          }

          // ---------------- Note detail (view mode) ----------------
          Column {
            id: detailCol
            visible: root.view === "detail"
            width: parent.width
            spacing: Style.space(12)

            Rectangle {
              width: parent.width
              height: Style.spacing.hairline
              color: root.bar.foreground
              opacity: 0.12
            }

            Item {
              width: parent.width
              height: Math.max(backButton.implicitHeight, detailTitle.implicitHeight, detailActions.implicitHeight)

              PanelActionButton {
                id: backButton
                anchors.left: parent.left
                anchors.leftMargin: -Style.space(8)
                anchors.verticalCenter: parent.verticalCenter
                iconText: "󰁍"
                tooltipText: "Back"
                foreground: root.bar.foreground
                fontFamily: root.bar.fontFamily
                onClicked: root.selectedNote = null
              }

              Column {
                id: detailTitle
                anchors.left: backButton.right
                anchors.right: detailActions.left
                anchors.leftMargin: Style.space(4)
                anchors.rightMargin: Style.space(8)
                anchors.verticalCenter: parent.verticalCenter
                spacing: Style.space(2)

                Text {
                  width: parent.width
                  elide: Text.ElideRight
                  text: root.selectedNote ? root.selectedNote.title : ""
                  textFormat: Text.PlainText
                  color: root.bar.foreground
                  font.family: root.bar.fontFamily
                  font.pixelSize: Style.font.title
                  font.bold: true
                }
                Text {
                  width: parent.width
                  elide: Text.ElideRight
                  visible: root.selectedNote && root.selectedNote.path
                  text: root.selectedNote ? root.selectedNote.path : ""
                  textFormat: Text.PlainText
                  color: Qt.darker(root.bar.foreground, 1.5)
                  font.family: root.bar.fontFamily
                  font.pixelSize: Style.font.caption
                }
              }

              Row {
                id: detailActions
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                spacing: Style.space(2)

                PanelActionButton {
                  iconText: "󰏫"
                  tooltipText: "Edit"
                  enabled: !root.editorSaving
                  foreground: root.bar.foreground
                  fontFamily: root.bar.fontFamily
                  onClicked: root.editNote(root.selectedNote)
                }
                PanelActionButton {
                  iconText: "󰆴"
                  tooltipText: root.confirmDelete ? "Click again to delete" : "Delete note"
                  hoverColor: Commons.Color.urgent
                  enabled: !root.editorSaving
                  foreground: root.bar.foreground
                  fontFamily: root.bar.fontFamily
                  onClicked: root.requestDelete()
                }
              }
            }

            Column {
              width: parent.width
              spacing: Style.space(8)

              NoteContent {
                visible: root.selectedNote && !root.selectedNote.isImage
                width: parent.width
                blocks: root.contentBlocks
                foreground: root.bar.foreground
                fontFamily: root.bar.fontFamily
                interactive: !root.hasTruncatedBlock(root.contentBlocks)
                onTaskToggled: function(blockIndex, itemIndex) {
                  root.toggleTask(blockIndex, itemIndex)
                }
              }

              Text {
                visible: root.selectedNote && root.selectedNote.isImage
                width: parent.width
                text: "This is an image note. Open it in the FUTO Notes app to view the image."
                color: Qt.darker(root.bar.foreground, 1.5)
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.body
                wrapMode: Text.WordWrap
              }

              Text {
                visible: root.confirmDelete
                width: parent.width
                text: "Click delete again to confirm — this removes the note."
                color: Commons.Color.urgent
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.caption
                wrapMode: Text.WordWrap
              }
            }
          }

          // ---------------- Notes list ----------------
          Column {
            id: notesCol
            visible: root.view === "list"
            width: parent.width
            spacing: Style.space(8)

            Row {
              width: parent.width
              spacing: Style.space(8)

              Text {
                text: root.notes.length + (root.notes.length === 1 ? " note" : " notes")
                color: Qt.darker(root.bar.foreground, 1.3)
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.bodySmall
              }
              Text {
                visible: root.loading
                text: "Syncing…"
                color: Qt.darker(root.bar.foreground, 1.3)
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.bodySmall
              }
            }

            Rectangle {
              width: parent.width
              height: Style.spacing.hairline
              color: root.bar.foreground
              opacity: 0.12
            }

            Column {
              width: parent.width
              spacing: 0
              Repeater {
                model: root.notes
                delegate: NoteRow {
                  required property var modelData
                  width: parent.width
                  title: modelData.title || ""
                  path: modelData.path || ""
                  isImage: modelData.isImage === true
                  foreground: root.bar.foreground
                  fontFamily: root.bar.fontFamily
                  selected: root.selectedNote && root.selectedNote.id === modelData.id
                  onActivated: root.selectedNote = modelData
                }
              }
              Item {
                visible: root.notes.length === 0 && !root.loading && root.errorMessage === ""
                width: parent.width
                height: Style.space(72)
                Text {
                  anchors.centerIn: parent
                  text: "No notes yet — create one, or sync from the Futo Notes app."
                  color: Qt.darker(root.bar.foreground, 1.5)
                  font.family: root.bar.fontFamily
                  font.pixelSize: Style.font.body
                }
              }
            }

            Text {
              visible: root.errorMessage !== ""
              text: root.errorMessage
              textFormat: Text.PlainText
              color: Commons.Color.urgent
              font.family: root.bar.fontFamily
              font.pixelSize: Style.font.bodySmall
              wrapMode: Text.WordWrap
            }
          }

        }
      }
    }
  }
}
