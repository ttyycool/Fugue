-- Local command-palette, search and mode example. No server or remote session.
fugue.action{
  name = "work_tab",
  title = "Open Work Tab",
  description = "Create a tab for the current local workspace.",
  keywords = "project daily",
  run = function(ctx) fugue.client.queue("client.tab.new") end,
}
fugue.bind("cmd+[KeyY]", "work_tab")
fugue.bind("ctrl+b>c", "client.tab.new")
fugue.bind("ctrl+b>f12", "work_tab")
fugue.bind("cmd+r", "client.mode.enter", { name = "navigation", once = true })
fugue.mode("navigation", { exclusive = false })
fugue.bind("navigation/left", "pane.focus.left")
fugue.bind("navigation/right", "pane.focus.right")
fugue.unbind("navigation/cmd+w")
