local prefix = "ctrl+b>"
for key, action in pairs({c = "client.tab.new", z = "pane.zoom"}) do
  fugue.bind(prefix .. key, action)
end
fugue.unbind("cmd+d", "pane.split.right")
fugue.mode("resize", { exclusive = true })
fugue.bind("cmd+r", "client.mode.enter", { name = "resize", once = true })
fugue.bind("resize/left", "pane.resize", { direction = "left", amount = 10 })
