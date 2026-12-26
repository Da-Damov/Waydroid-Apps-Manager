function onQuery(query)
  local title = noctalia.tr("title")
  local text = noctalia.string.trim(query)
  if text == "" or noctalia.fuzzyScore(text, title) then
    launcher.setResults(query, {
      { id = "open", title = title, glyph = "device-mobile" },
    })
  else
    launcher.setResults(query, {})
  end
end

function onActivate(id)
  if id == "open" then
    noctalia.togglePanel("da-damov/waydroid-apps-manager:manager")
  end
end
