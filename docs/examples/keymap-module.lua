-- Local configuration example. Save as Fugue's init.lua and use View > Reload Config.
local keys = { c = "client.tab.new", z = "pane.zoom" }
for key, action in pairs(keys) do
  fugue.bind("ctrl+b>" .. key, action)
end
fugue.unbind("cmd+d", "pane.split.right")
fugue.mode("navigation", { exclusive = false })
fugue.bind("cmd+r", "client.mode.enter", { name = "navigation", once = true })
fugue.bind("navigation/j", "pane.focus.down")
fugue.action{
  name = "next_pane",
  title = "Focus Next Pane",
  run = function() fugue.client.queue("pane.focus_next") end,
}
fugue.bind("cmd+alt+j", "next_pane")
