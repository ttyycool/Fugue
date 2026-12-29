-- Arguments without a type field use the reference app's shorthand. A trailing ? is optional.
fugue.action{
  name = "work_tab",
  title = "Work Tab",
  args = { index = "integer", label = "string?" },
  run = function(ctx, args)
    -- As in the reference app, argument-schema messages are warnings. An action may decide
    -- how to handle its arguments and may still execute after a warning.
    fugue.client.queue("client.tab.new")
  end,
}
fugue.bind("cmd+y", "work_tab", { index = "daily" }) -- warning beside this key
fugue.bind("cmd+u", "work_tab", { index = 2, label = "Work" })
