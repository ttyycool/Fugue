-- Functions are shown as the client.key.forward action in Shortcuts.
fugue.action{
  name = "work_tab",
  title = "Open Work Tab",
  run = function() fugue.client.queue("client.tab.new") end,
}
fugue.bind("cmd+k", function(ctx, event)
  fugue.invoke("work_tab")
  return true
end)
fugue.bind("ctrl+b>c", function(ctx, event) return false end)
fugue.mode("navigation", { exclusive = false })
fugue.bind("navigation/j", "pane.focus.down")
-- In Shortcuts, search navigation/j or root/ctrl+b>c to select a scope.
