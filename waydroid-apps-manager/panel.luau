local appsDir = "~/.local/share/applications"
local iconsDir = "~/.local/share/waydroid/data/icons"

local categories = {
  ["com.android.calculator2"] = "X-WayDroid-App;Utility;",
  ["com.android.deskclock"] = "X-WayDroid-App;Utility;",
  ["com.android.documentsui"] = "X-WayDroid-App;Utility;",
  ["com.android.gallery3d"] = "X-WayDroid-App;Graphics;",
  ["com.android.settings"] = "X-WayDroid-App;System;",
  ["com.android.vending"] = "X-WayDroid-App;Network;",
  ["com.google.android.apps.messaging"] = "X-WayDroid-App;Network;",
  ["com.google.android.contacts"] = "X-WayDroid-App;Office;",
  ["com.google.android.googlequicksearchbox"] = "X-WayDroid-App;Network;",
  ["org.lineageos.aperture"] = "X-WayDroid-App;Graphics;",
  ["org.lineageos.eleven"] = "X-WayDroid-App;AudioVideo;",
  ["org.lineageos.etar"] = "X-WayDroid-App;Office;",
  ["org.lineageos.jelly"] = "X-WayDroid-App;Network;",
  ["org.lineageos.recorder"] = "X-WayDroid-App;AudioVideo;",
}

local state = "checking"
local apps = {}
local busy = false
local picking = false
local confirmRemove = nil
local isOpen = false
local closeButton = true
local statusSeq = 0
local listSeq = 0
local startTicks = 0
local pollInFlight = false
local deferredRefresh = nil
local render

local function desktopPath(packageName)
  return appsDir .. "/waydroid." .. packageName .. ".desktop"
end

local function shellQuote(value)
  return "'" .. value:gsub("'", "'\\''") .. "'"
end

local function parseDesktop(content)
  local entry = {}
  local section = nil
  local normalized = content:gsub("\r\n", "\n")
  for line in (normalized .. "\n"):gmatch("(.-)\n") do
    local header = line:match("^%[(.-)%]%s*$")
    if header then
      section = header
    elseif section == "Desktop Entry" then
      local key, value = line:match("^([%w_%-]+)%s*=%s*(.-)%s*$")
      if key then
        entry[key] = value
      end
    end
  end
  local hidden = (entry.NoDisplay or ""):lower() == "true" or (entry.Hidden or ""):lower() == "true"
  entry.visible = not hidden
  return entry
end

local function decorate(app, content)
  local entry = content and parseDesktop(content) or nil
  app.hasShortcut = entry ~= nil and entry.visible
  local icon = entry and entry.Icon or nil
  if not icon or icon == "" then
    icon = iconsDir .. "/" .. app.package .. ".png"
  end
  if noctalia.fileExists(icon) then
    app.icon = icon
  else
    app.icon = nil
  end
end

local function decorateQueue(list, index, seq)
  if seq ~= listSeq or index > #list then
    return
  end
  local app = list[index]
  local accepted = noctalia.readFileAsync(desktopPath(app.package), function(content)
    if seq ~= listSeq then
      return
    end
    decorate(app, content)
    if isOpen then
      render()
    end
    decorateQueue(list, index + 1, seq)
  end)
  if not accepted then
    decorate(app, noctalia.readFile(desktopPath(app.package)))
    if isOpen then
      render()
    end
    decorateQueue(list, index + 1, seq)
  end
end

local function parseApps(output)
  local list = {}
  local current = nil
  local normalized = (output or ""):gsub("\r\n", "\n")
  for line in (normalized .. "\n"):gmatch("(.-)\n") do
    local name = line:match("^Name:%s*(.-)%s*$")
    if name then
      current = { name = name }
    else
      local packageName = line:match("^packageName:%s*(.-)%s*$")
      if packageName and current then
        current.package = packageName
        table.insert(list, current)
        current = nil
      end
    end
  end
  return list
end

local function buildDesktop(app, visible)
  return table.concat({
    "[Desktop Entry]",
    "Type=Application",
    "Name=" .. app.name,
    "Exec=waydroid app launch " .. app.package,
    "Icon=" .. noctalia.expandPath(iconsDir .. "/" .. app.package .. ".png"),
    "Categories=" .. (categories[app.package] or "X-WayDroid-App;Utility;"),
    "X-Purism-FormFactor=Workstation;Mobile;",
    "NoDisplay=" .. (visible and "false" or "true"),
  }, "\n") .. "\n"
end

local function updateDesktop(content, visible)
  local normalized = content:gsub("\r\n", "\n"):gsub("\n+$", "")
  local lines = {}
  for line in (normalized .. "\n"):gmatch("(.-)\n") do
    table.insert(lines, line)
  end
  local output = {}
  local section = nil
  local entrySeen = false
  local noDisplayWritten = false
  local value = visible and "false" or "true"
  for _, line in ipairs(lines) do
    local header = line:match("^%[(.-)%]%s*$")
    if header then
      if section == "Desktop Entry" and not noDisplayWritten then
        local position = #output
        while position > 0 and output[position] == "" do
          position -= 1
        end
        table.insert(output, position + 1, "NoDisplay=" .. value)
        noDisplayWritten = true
      end
      section = header
      if header == "Desktop Entry" then
        entrySeen = true
      end
      table.insert(output, line)
    elseif section == "Desktop Entry" and line:match("^NoDisplay%s*=") then
      if not noDisplayWritten then
        table.insert(output, "NoDisplay=" .. value)
        noDisplayWritten = true
      end
    elseif not (section == "Desktop Entry" and line:match("^Hidden%s*=")) then
      table.insert(output, line)
    end
  end
  if entrySeen and not noDisplayWritten then
    table.insert(output, "NoDisplay=" .. value)
  end
  return table.concat(output, "\n") .. "\n"
end

local function updateDesktopDatabase()
  if noctalia.commandExists("update-desktop-database") then
    noctalia.runAsync({ "update-desktop-database", noctalia.expandPath(appsDir) })
  end
end

local function setShortcut(app, visible)
  if busy then
    return
  end
  local path = desktopPath(app.package)
  local content = noctalia.readFile(path)
  if not content or not content:find("%[Desktop Entry%]") then
    if not visible then
      render()
      return
    end
    content = buildDesktop(app, visible)
  else
    content = updateDesktop(content, visible)
  end
  noctalia.mkdirAll(appsDir)
  local ok = noctalia.writeFile(path, content)
  if not ok then
    noctalia.notifyError(noctalia.tr("title"), noctalia.tr("shortcut_failed"))
    render()
    return
  end
  updateDesktopDatabase()
  decorate(app, noctalia.readFile(desktopPath(app.package)))
  render()
end

local function loadApps(after)
  listSeq += 1
  local seq = listSeq
  if #apps == 0 then
    state = "loading"
    render()
  end
  local accepted = noctalia.runAsync({ "waydroid", "app", "list" }, function(result)
    if seq ~= listSeq then
      return
    end
    if result.exitCode ~= 0 then
      state = "error"
      render()
      if after then
        after(nil)
      end
      return
    end
    local list = parseApps(result.stdout)
    for _, app in ipairs(list) do
      app.hasShortcut = false
      app.icon = nil
    end
    apps = list
    state = "ready"
    render()
    if after then
      after(list)
    end
    decorateQueue(list, 1, seq)
  end, 10000)
  if not accepted then
    state = "error"
    render()
    if after then
      after(nil)
    end
  end
end

local function isReadyStatus(output)
  local session = (output or ""):match("Session:%s*([^\r\n]+)")
  local container = (output or ""):match("Container:%s*([^\r\n]+)")
  if not session or not session:find("RUNNING", 1, true) then
    return false
  end
  return container == nil or not container:find("STOPPED", 1, true)
end

local function pollStart()
  if pollInFlight then
    return
  end
  pollInFlight = true
  startTicks += 1
  noctalia.runAsync({ "waydroid", "status" }, function(result)
    pollInFlight = false
    if state ~= "starting" then
      return
    end
    if result.exitCode == 0 and isReadyStatus(result.stdout) then
      panel.setWantsSecondTicks(false)
      startTicks = 0
      state = "loading"
      loadApps()
    elseif startTicks >= 30 then
      panel.setWantsSecondTicks(false)
      startTicks = 0
      state = "stopped"
      render()
      noctalia.notifyError(noctalia.tr("title"), noctalia.tr("start_failed"))
    end
  end, 2000)
end

local function startSession()
  if state == "starting" or busy then
    return
  end
  if not noctalia.commandExists("waydroid") then
    state = "missing"
    render()
    return
  end
  state = "starting"
  startTicks = 0
  render()
  local accepted = noctalia.runAsync({ "waydroid", "session", "start" })
  if not accepted then
    state = "stopped"
    render()
    noctalia.notifyError(noctalia.tr("title"), noctalia.tr("start_failed"))
    return
  end
  panel.setWantsSecondTicks(true)
end

local function checkSession()
  if not noctalia.commandExists("waydroid") then
    state = "missing"
    render()
    return
  end
  statusSeq += 1
  local seq = statusSeq
  state = "checking"
  render()
  local accepted = noctalia.runAsync({ "waydroid", "status" }, function(result)
    if seq ~= statusSeq or state == "starting" then
      return
    end
    if result.exitCode == 0 and isReadyStatus(result.stdout) then
      state = "loading"
      loadApps()
    else
      state = "stopped"
      render()
    end
  end, 3000)
  if not accepted then
    state = "stopped"
    render()
  end
end

local function installApk(path)
  if busy or state ~= "ready" then
    return
  end
  busy = true
  render()
  local accepted = noctalia.runAsync({ "waydroid", "app", "install", path }, function(result)
    busy = false
    if result.exitCode == 0 then
      noctalia.notify(noctalia.tr("title"), noctalia.tr("installed"))
      deferredRefresh = noctalia.nowMs() + 1000
      loadApps()
      panel.setWantsSecondTicks(true)
    else
      render()
      noctalia.notifyError(noctalia.tr("title"), noctalia.tr("install_failed"))
    end
  end, 60000)
  if not accepted then
    busy = false
    render()
    noctalia.notifyError(noctalia.tr("title"), noctalia.tr("install_failed"))
  end
end

local function pickApk()
  if busy or picking then
    return
  end
  if not noctalia.commandExists("zenity") then
    noctalia.notifyError(noctalia.tr("title"), noctalia.tr("zenity_missing"))
    return
  end
  picking = true
  local command = "path=$(zenity --file-selection --title=" .. shellQuote(noctalia.tr("select_apk"))
    .. " --file-filter=" .. shellQuote("Android packages (*.apk) | *.apk") .. " 2>/dev/null); "
    .. "if [ -n \"$path\" ]; then printf '%s\\n' \"$path\"; fi; echo __PICK_END__"
  local accepted = noctalia.runStream(command, function(line)
    local value = noctalia.string.trim(line)
    if value == "__PICK_END__" then
      picking = false
      return
    end
    if value ~= "" then
      picking = false
      installApk(value)
    end
  end)
  if not accepted then
    picking = false
    noctalia.notifyError(noctalia.tr("title"), noctalia.tr("install_failed"))
  end
end

local function finishRemove(app, ok)
  busy = false
  if ok then
    local remaining = {}
    for _, item in ipairs(apps) do
      if item.package ~= app.package then
        table.insert(remaining, item)
      end
    end
    apps = remaining
    noctalia.removeFile(desktopPath(app.package))
    updateDesktopDatabase()
    noctalia.notify(noctalia.tr("title"), noctalia.tr("removed", { name = app.name }))
    render()
    loadApps()
  else
    render()
    noctalia.notifyError(noctalia.tr("title"), noctalia.tr("remove_failed"))
  end
end

local function checkRemoved(app, attempts, onPresent)
  local accepted = noctalia.runAsync({ "sleep", "1" }, function()
    local listed = noctalia.runAsync({ "waydroid", "app", "list" }, function(result)
      if result.exitCode ~= 0 then
        finishRemove(app, false)
        return
      end
      local installed = false
      for _, item in ipairs(parseApps(result.stdout)) do
        if item.package == app.package then
          installed = true
          break
        end
      end
      if not installed then
        finishRemove(app, true)
      elseif attempts > 1 then
        checkRemoved(app, attempts - 1, onPresent)
      elseif onPresent then
        onPresent()
      else
        finishRemove(app, false)
      end
    end, 10000)
    if not listed then
      finishRemove(app, false)
    end
  end, 5000)
  if not accepted then
    finishRemove(app, false)
  end
end

local function removeSystemApp(app)
  if not noctalia.commandExists("zenity") or not noctalia.commandExists("sudo") then
    finishRemove(app, false)
    return
  end
  local command = "pass=$(zenity --password --title=" .. shellQuote(noctalia.tr("password_prompt"))
    .. " 2>/dev/null) || exit 1; "
    .. "printf '%s\\n' \"$pass\" | sudo -S -p '' waydroid shell -- pm uninstall --user 0 "
    .. shellQuote(app.package)
  local accepted = noctalia.runAsync({ "sh", "-c", command }, function(result)
    if result.exitCode ~= 0 then
      finishRemove(app, false)
      return
    end
    checkRemoved(app, 2, nil)
  end, 60000)
  if not accepted then
    finishRemove(app, false)
  end
end

local function removeApp(app)
  if busy then
    return
  end
  busy = true
  confirmRemove = nil
  render()
  local accepted = noctalia.runAsync({ "waydroid", "app", "remove", app.package }, function(result)
    if result.exitCode ~= 0 then
      removeSystemApp(app)
      return
    end
    checkRemoved(app, 2, function()
      removeSystemApp(app)
    end)
  end, 60000)
  if not accepted then
    busy = false
    render()
    noctalia.notifyError(noctalia.tr("title"), noctalia.tr("remove_failed"))
  end
end

local function refresh()
  if busy or state == "starting" then
    return
  end
  confirmRemove = nil
  checkSession()
end

local function iconNode(app)
  if app.icon then
    return ui.image({
      path = app.icon,
      width = 28,
      height = 28,
      radius = 6,
      fit = "contain",
    })
  end
  return ui.glyph({ name = "device-mobile", size = 22, color = "on_surface_variant", width = 28 })
end

render = function()
  if not isOpen then
    return
  end
  local header = {
    ui.label({
      text = noctalia.tr("title"),
      fontSize = 16,
      fontWeight = "bold",
      color = "on_surface",
      flexGrow = 1,
    }),
  }
  if state == "ready" then
    table.insert(header, ui.button({
      key = "install",
      glyph = "file-plus",
      variant = "ghost",
      tooltip = noctalia.tr("install_apk"),
      enabled = not busy,
      onClick = pickApk,
    }))
  end
  if state ~= "missing" then
    table.insert(header, ui.button({
      key = "refresh",
      glyph = "refresh",
      variant = "ghost",
      tooltip = noctalia.tr("refresh"),
      enabled = not busy,
      onClick = refresh,
    }))
  end
  if closeButton then
    table.insert(header, ui.button({
      key = "close",
      glyph = "x",
      variant = "ghost",
      tooltip = noctalia.tr("close"),
      onClick = function()
        panel.close()
      end,
    }))
  end

  local body
  if state == "missing" then
    body = ui.column({ flexGrow = 1, align = "center", justify = "center" }, {
      ui.label({ text = noctalia.tr("not_installed"), color = "on_surface_variant" }),
    })
  elseif state == "stopped" then
    body = ui.column({ flexGrow = 1, align = "center", justify = "center", gap = 12 }, {
      ui.label({ text = noctalia.tr("not_running"), color = "on_surface_variant" }),
      ui.button({ text = noctalia.tr("start"), variant = "primary", onClick = startSession }),
    })
  elseif state == "starting" then
    body = ui.column({ flexGrow = 1, align = "center", justify = "center" }, {
      ui.label({ text = noctalia.tr("starting"), color = "on_surface_variant" }),
    })
  elseif state == "checking" or state == "loading" then
    body = ui.column({ flexGrow = 1, align = "center", justify = "center" }, {
      ui.label({ text = noctalia.tr("loading"), color = "on_surface_variant" }),
    })
  elseif state == "error" then
    body = ui.column({ flexGrow = 1, align = "center", justify = "center" }, {
      ui.label({ text = noctalia.tr("load_failed"), color = "on_surface_variant" }),
    })
  elseif #apps == 0 then
    body = ui.column({ flexGrow = 1, align = "center", justify = "center" }, {
      ui.label({ text = noctalia.tr("no_apps"), color = "on_surface_variant" }),
    })
  else
    local rows = {}
    for _, app in ipairs(apps) do
      local packageName = app.package
      local row
      if confirmRemove == packageName then
        row = ui.row({ key = "app-" .. packageName, align = "center", gap = 10, paddingV = 4 }, {
          iconNode(app),
          ui.label({ text = app.name, flexGrow = 1, maxLines = 1 }),
          ui.button({
            glyph = "x",
            variant = "ghost",
            tooltip = noctalia.tr("cancel"),
            enabled = not busy,
            onClick = function()
              confirmRemove = nil
              render()
            end,
          }),
          ui.button({
            glyph = "check",
            variant = "destructive",
            tooltip = noctalia.tr("remove"),
            enabled = not busy,
            onClick = function()
              removeApp(app)
            end,
          }),
        })
      else
        row = ui.row({ key = "app-" .. packageName, align = "center", gap = 10, paddingV = 4 }, {
          iconNode(app),
          ui.label({ text = app.name, flexGrow = 1, maxLines = 1 }),
          ui.toggle({
            key = "shortcut-" .. packageName,
            checked = app.hasShortcut,
            enabled = not busy,
            onChange = function(value)
              setShortcut(app, value == "true" or value == true)
            end,
          }),
          ui.button({
            key = "remove-" .. packageName,
            glyph = "trash",
            variant = "ghost",
            tooltip = noctalia.tr("remove"),
            enabled = not busy,
            onClick = function()
              confirmRemove = packageName
              render()
            end,
          }),
        })
      end
      table.insert(rows, row)
    end
    body = ui.scroll({ flexGrow = 1, gap = 2 }, rows)
  end

  panel.render(ui.column({ flexGrow = 1, gap = 12 }, {
    ui.row({ align = "center", justify = "space_between", gap = 8 }, header),
    body,
  }))
end

function update()
  if state == "starting" then
    pollStart()
  end
  if deferredRefresh ~= nil and noctalia.nowMs() >= deferredRefresh then
    deferredRefresh = nil
    if state == "ready" then
      loadApps()
    end
  end
  if state ~= "starting" and deferredRefresh == nil then
    panel.setWantsSecondTicks(false)
  end
end

function onOpen()
  isOpen = true
  closeButton = noctalia.getSetting("shell.show_close_buttons") ~= false
  deferredRefresh = nil
  picking = false
  if busy then
    render()
    return
  end
  if state == "starting" then
    render()
    panel.setWantsSecondTicks(true)
    pollStart()
    return
  end
  checkSession()
end

function onClose()
  isOpen = false
  confirmRemove = nil
  picking = false
end
