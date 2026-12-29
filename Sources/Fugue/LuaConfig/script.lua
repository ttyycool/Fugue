-- Fugue's Lua script runtime for `fugue do SCRIPT`. Source interpreter: Lua 5.1.5.
-- common.lua is loaded first. Every call into Fugue goes through _fugue_host.
local host, stop = _fugue_host, _fugue_stop
_fugue_host, _fugue_stop = nil, nil
local encode, decode = _fugue_json_encode, _fugue_json_decode

local loading = true
local setup = {}
local handlers = {}          -- { {name=, fn=} }
local timers = {}            -- id -> timer
local timer_seq = 0
local active_timer_count = 0
local MAX_TIMERS = 1024
local pending_events = {}    -- events polled while busy, for handlers and fugue.wait
local MAX_PENDING = 10000
local processes = {}         -- exec id -> handle
local units = {}             -- stack of lists of handles started in the running unit
local actions = {}
local script_ctx = {}
local current_ctx = script_ctx
local deadline = nil
local fail_fast = false
local stopped_listening = false

local function call_host(op, payload, data)
  local text, err = encode(payload or {})
  if not text then error(err, 0) end
  local json, raw = host(op, text, data)
  local value = json and decode(json) or {}
  return value or {}, raw
end

local function report(message)
  call_host("error", { message = tostring(message) })
  if fail_fast then stop(1) end
end

local function now() return call_host("now").t end

local function copy(t)
  local result = {}
  for k, v in pairs(t or {}) do result[k] = v end
  return result
end

-- Turns a wire event into the ev and ctx a handler sees.
local function flatten(wire)
  local ev, ctx, names = {}, {}, {}
  if wire.type == "session_event" then
    local sid = wire.payload.session_id
    local inner = wire.payload.event or {}
    if inner.type == "block_event" then
      local p = inner.payload or {}
      ev = copy(p.payload)
      ev.type, ev.block_id, ev.creator_name, ev.name, ev.payload = "block_event", p.block_id, p.creator_name, p.name, p.payload or {}
      names[#names + 1] = "block_event"
      names[#names + 1] = tostring(p.creator_name) .. "." .. tostring(p.name)
      if p.creator_name == "com.superlogical.terminal" then names[#names + 1] = "terminal." .. tostring(p.name) end
    else
      ev = copy(inner.payload)
      ev.type, ev.payload = inner.type, inner.payload or {}
      names[#names + 1] = inner.type
    end
    ev.session_id = sid
    ctx.session_id, ctx.block_id = sid, ev.block_id
    ev.session_scope = true
  else
    ev = copy(wire.payload)
    ev.type, ev.payload = wire.type, wire.payload or {}
    ev.session_id = ev.session_id or (type(ev.session) == "table" and ev.session.session_id) or nil
    ctx.session_id = ev.session_id
    names[#names + 1] = wire.type
  end
  ctx.origin = "event"
  local scope = ev.session_scope; ev.session_scope = nil
  return ev, ctx, names, scope
end

local function matches_name(names, wanted)
  for _, n in ipairs(names) do if n == wanted then return true end end
  return false
end

-- Units: commands started in the top level, a handler or a timer stop when it returns.
local function begin_unit() units[#units + 1] = {} end
local function end_unit()
  local list = table.remove(units)
  for _, h in ipairs(list or {}) do
    if not h.detached and h.result == nil then call_host("exec_kill", { id = h.id, signal = "SIGTERM" }) end
  end
end

local dispatch_item -- forward

-- Polls once for up to `timeout` seconds (nil waits). Exec output and exits are
-- handled at once; events are returned to the caller.
local function poll(timeout)
  local item, raw = call_host("poll", { timeout = timeout })
  if item.kind == nil then return nil end
  return dispatch_item(item, raw)
end

function dispatch_item(item, raw)
  if item.kind == "event" then return item end
  if item.kind == "ended" then
    if not stopped_listening then
      stopped_listening = true
      if #handlers > 0 then call_host("error", { message = "the Fugue event connection ended: " .. tostring(item.error or "closed") }) end
    end
    return item
  end
  local h = processes[item.id]
  if not h then return nil end
  if item.kind == "output" then
    local fn = h.callbacks[item.stream]
    if type(fn) == "function" then
      local ok, err = pcall(fn, raw or "")
      if not ok then report(err) end
    end
  elseif item.kind == "exit" then
    local r = item.result or {}
    raw = raw or ""
    local n = item.stdout_length or 0
    r.stdout, r.stderr = raw:sub(1, n), raw:sub(n + 1)
    if item.discard_stdout then r.stdout = "" end
    if item.discard_stderr then r.stderr = "" end
    h.result = r
    processes[item.id] = nil
  end
  return nil
end

local function queue_event(item)
  if #pending_events >= MAX_PENDING then table.remove(pending_events, 1) end
  pending_events[#pending_events + 1] = item
end

-- Waits until `seconds` pass (nil: forever) or `done()` is true, keeping events for later.
local function wait_until(seconds, done)
  local limit = seconds and (now() + seconds) or nil
  while not (done and done()) do
    local remaining = limit and (limit - now()) or nil
    if remaining and remaining <= 0 then return false end
    local item = poll(remaining)
    if item and item.kind == "event" then queue_event(item) end
    if item and item.kind == "ended" and done == nil and limit == nil then return false end
  end
  return true
end

-- API calls --------------------------------------------------------------

local function ok_or_nil(response)
  if response.ok then return response.result end
  return nil, response.error or "call failed"
end

local function with_session(args)
  args = copy(args)
  if args.session_id == nil then args.session_id = current_ctx.session_id or setup.session_id end
  return args
end

fugue = {}

function fugue.call(method, args)
  if type(method) ~= "string" then return nil, "method must be a string" end
  if args ~= nil and type(args) ~= "table" then return nil, "args must be a table" end
  if method:match("^session%.") and method ~= "session.list" and method ~= "session.help" then args = with_session(args) end
  local ok, response = pcall(call_host, "call", { method = method, args = args or {} })
  if not ok then return nil, tostring(response) end
  return ok_or_nil(response)
end

fugue.session = setmetatable({}, { __index = function(_, method)
  if type(method) ~= "string" then return nil end
  return function(args)
    if args ~= nil and type(args) ~= "table" then return nil, "fugue.session." .. method .. ": expected a table" end
    return fugue.call("session." .. method, with_session(args))
  end
end })

fugue.block = {
  call = function(creator, method, args)
    if type(creator) ~= "string" or type(method) ~= "string" then return nil, "fugue.block.call: expected creator and method names" end
    if creator == "terminal" then creator = "com.superlogical.terminal" end
    args = copy(args)
    if args.block_id == nil then args.block_id = current_ctx.block_id or setup.block_id end
    if args.block_id == nil then return nil, "fugue.block.call: no block; pass block_id" end
    return fugue.call(creator .. "." .. method, args)
  end,
}

fugue.layout = _fugue_layout
fugue.json = {
  encode = function(value, opts) return encode(value, opts) end,
  decode = function(text) return decode(text) end,
}

function fugue.log(level, message)
  if message == nil then message, level = level, "info" end
  call_host("log", { level = tostring(level), message = tostring(message) })
end

-- Key bindings and hosts have no effect in a script.
function fugue.bind() end
function fugue.unbind() return 0 end
function fugue.mode() if not loading then error("fugue.mode is only available while loading", 2) end end
function fugue.bindings() if not loading then error("fugue.bindings is only available while loading", 2) end return {} end
function fugue.modes() if not loading then error("fugue.modes is only available while loading", 2) end return {} end
function fugue.host() if not loading then error("fugue.host is only available while loading", 2) end end

function fugue.action(item)
  if not loading then error("fugue.action is only available while loading", 2) end
  if type(item) ~= "table" or type(item.name) ~= "string" or type(item.run) ~= "function" then error("fugue.action: expected name and run", 2) end
  actions[item.name] = item
end

local depth = 0
function fugue.invoke(name, args)
  if type(name) ~= "string" then return nil, "action name must be a string" end
  local action = actions[name]
  if action then
    if depth >= 16 then return nil, "action nesting limit exceeded" end
    depth = depth + 1
    local ctx = copy(current_ctx); ctx.origin = "cli"
    local ok, result = pcall(action.run, ctx, args or {})
    depth = depth - 1
    if ok then return result end
    return nil, tostring(result)
  end
  local ok, response = pcall(call_host, "do", { action = name, args = args or {}, block_id = current_ctx.block_id or setup.block_id })
  if not ok then return nil, tostring(response) end
  if not response.ok then return nil, response.error end
  local result = response.result or {}
  if result.result ~= nil then return result.result end
  return true
end

fugue.client = {
  queue = function(name, args)
    if type(name) ~= "string" then error("fugue.client.queue: expected an action name", 2) end
    local response = call_host("do", { action = name, args = args or {}, block_id = current_ctx.block_id or setup.block_id })
    if not response.ok then error(response.error or "the app could not perform " .. name, 2) end
    return true
  end,
}

-- Commands ---------------------------------------------------------------

local Handle = {}
Handle.__index = Handle

local function start(argv, opts, streaming)
  if type(argv) ~= "table" or #argv == 0 then return nil, "fugue.exec: expected a list with the program and its arguments" end
  for i = 1, #argv do if type(argv[i]) ~= "string" then return nil, "fugue.exec: every argument must be a string" end end
  opts = opts or {}
  if type(opts) ~= "table" then return nil, "fugue.exec: options must be a table" end
  local payload = { argv = argv, cwd = opts.cwd, clear_env = opts.clear_env == true, timeout = opts.timeout, detach = opts.detach == true }
  local env, removed = {}, {}
  for k, v in pairs(opts.env or {}) do
    if v == false then removed[#removed + 1] = tostring(k) else env[tostring(k)] = tostring(v) end
  end
  payload.env, payload.unset = env, removed
  local callbacks = {}
  for _, stream in ipairs({ "stdout", "stderr" }) do
    local v = opts[stream]
    if v == false then payload[stream] = "discard"
    elseif type(v) == "function" then
      if not streaming then return nil, "fugue.exec: " .. stream .. " can be a function only with fugue.exec.start" end
      payload[stream] = "stream"; callbacks[stream] = v
    else payload[stream] = "capture" end
  end
  local data
  if type(opts.stdin) == "string" then payload.stdin = "data"; data = opts.stdin
  elseif opts.stdin == true and streaming then payload.stdin = "pipe"
  else payload.stdin = "null" end
  for k in pairs(opts) do
    if k ~= "cwd" and k ~= "env" and k ~= "clear_env" and k ~= "stdin" and k ~= "timeout" and k ~= "stdout" and k ~= "stderr" and k ~= "text" and k ~= "detach" then
      call_host("log", { level = "warn", message = "fugue.exec: unknown option " .. tostring(k) })
    end
  end
  local response = call_host("exec_start", payload, data)
  if not response.ok then return nil, response.error end
  local h = setmetatable({ id = response.id, pid = response.pid, callbacks = callbacks, detached = opts.detach == true }, Handle)
  processes[h.id] = h
  local unit = units[#units]
  if unit then unit[#unit + 1] = h end
  return h
end

function Handle:wait(seconds)
  local finished = wait_until(seconds, function() return self.result ~= nil end)
  if not finished then return nil, "timeout" end
  return self.result
end
function Handle:write(data)
  if type(data) ~= "string" then return nil, "expected a string" end
  local response = call_host("exec_write", { id = self.id }, data)
  if response.ok then return true end
  return nil, response.error
end
function Handle:close_stdin() call_host("exec_close_stdin", { id = self.id }) end
function Handle:kill(signal)
  local response = call_host("exec_kill", { id = self.id, signal = signal or "SIGTERM" })
  if response.ok then return true end
  return nil, response.error
end
function Handle:running()
  if self.result ~= nil then return false end
  return call_host("exec_running", { id = self.id }).running == true
end

fugue.exec = setmetatable({
  start = function(argv, opts) return start(argv, opts, true) end,
}, { __call = function(_, argv, opts)
  local h, err = start(argv, opts, false)
  if not h then return nil, err end
  return h:wait()
end })

-- Time and events --------------------------------------------------------

function fugue.sleep(seconds)
  if type(seconds) ~= "number" or seconds < 0 then error("fugue.sleep: expected a number of seconds", 2) end
  wait_until(seconds)
end

local function filter_matches(filter, ev, ctx)
  if filter == nil then return true end
  if type(filter) == "function" then return filter(ev, ctx) == true end
  for k, v in pairs(filter) do if ev[k] ~= v then return false end end
  return true
end

function fugue.wait(event, filter, timeout)
  if type(event) ~= "string" then error("fugue.wait: expected an event name", 2) end
  if type(filter) == "number" and timeout == nil then filter, timeout = nil, filter end
  if filter ~= nil and type(filter) ~= "table" and type(filter) ~= "function" then error("fugue.wait: filter must be a table or function", 2) end
  if not setup.events then return nil, setup.events_error or "events are unavailable" end
  local function check(item)
    local ev, ctx, names = flatten(item.event)
    if matches_name(names, event) and filter_matches(filter, ev, ctx) then return ev, ctx end
  end
  for i, item in ipairs(pending_events) do
    local ev, ctx = check(item)
    if ev then table.remove(pending_events, i); return ev, ctx end
  end
  local limit = timeout and (now() + timeout) or nil
  while true do
    local remaining = limit and (limit - now()) or nil
    if remaining and remaining <= 0 then return nil, "timeout" end
    local item = poll(remaining)
    if item and item.kind == "event" then
      local ev, ctx = check(item)
      if ev then return ev, ctx end
      queue_event(item)
    elseif item and item.kind == "ended" then
      return nil, "the Fugue event connection ended"
    end
  end
end

function fugue.on(event, fn)
  if not loading then error("fugue.on is only available while the script first runs", 2) end
  if type(event) ~= "string" or type(fn) ~= "function" then error("fugue.on: expected an event name and a function", 2) end
  if not setup.events then error(setup.events_error or "events are unavailable", 2) end
  handlers[#handlers + 1] = { name = event, fn = fn }
end

function fugue.stop(code)
  if code ~= nil and type(code) ~= "number" then error("fugue.stop: expected an exit status", 2) end
  stop(code or 0)
end

local Timer = {}
Timer.__index = Timer
function Timer:cancel()
  if timers[self.id] then timers[self.id] = nil; active_timer_count = active_timer_count - 1 end
end
function Timer:active() return timers[self.id] ~= nil end

local function add_timer(seconds, fn, interval, name)
  if type(seconds) ~= "number" or seconds < 0 or (interval and seconds <= 0) then error(name .. ": expected a number of seconds" .. (interval and " greater than zero" or ""), 3) end
  if type(fn) ~= "function" then error(name .. ": expected a function", 3) end
  if active_timer_count >= MAX_TIMERS then
    call_host("error", { message = "a script can have at most " .. MAX_TIMERS .. " timers" })
    stop(1)
  end
  timer_seq = timer_seq + 1
  local t = setmetatable({ id = timer_seq, fn = fn, interval = interval, due = now() + seconds }, Timer)
  timers[t.id] = t; active_timer_count = active_timer_count + 1
  return t
end
function fugue.after(seconds, fn) return add_timer(seconds, fn, nil, "fugue.after") end
function fugue.every(seconds, fn) return add_timer(seconds, fn, seconds, "fugue.every") end

local function run_unit(ctx, fn, ...)
  local previous = current_ctx
  current_ctx = ctx
  begin_unit()
  local ok, err = pcall(fn, ...)
  end_unit()
  current_ctx = previous
  if not ok then report(err) end
end

local function fire_due_timers()
  local t0 = now()
  local due = {}
  for _, t in pairs(timers) do if t.due <= t0 then due[#due + 1] = t end end
  table.sort(due, function(a, b) if a.due == b.due then return a.id < b.id end return a.due < b.due end)
  for _, t in ipairs(due) do
    if timers[t.id] then
      if t.interval then
        t.due = t.due + t.interval
        local current = now()
        if t.due <= current then t.due = current + t.interval end
      else
        timers[t.id] = nil; active_timer_count = active_timer_count - 1
      end
      local ctx = copy(script_ctx); ctx.origin = "timer"
      run_unit(ctx, t.fn, ctx)
    end
  end
end

local function next_due()
  local soonest
  for _, t in pairs(timers) do if soonest == nil or t.due < soonest then soonest = t.due end end
  return soonest
end

local function in_scope(ev, scope_flag)
  if setup.all then return true end
  if not scope_flag then return false end   -- server events need --all
  if setup.scope_session then return ev.session_id == setup.scope_session end
  return true
end

local function handle_event(item)
  local ev, ctx, names, session_scoped = flatten(item.event)
  if not setup.all and setup.scope_session and ev.type == "session_destroyed" and ev.session_id == setup.scope_session then
    for _, h in ipairs(handlers) do
      if matches_name(names, h.name) then run_unit(ctx, h.fn, ctx, ev) end
    end
    stop(0)
  end
  if not in_scope(ev, session_scoped) then return end
  for _, h in ipairs(handlers) do
    if matches_name(names, h.name) then
      run_unit(ctx, h.fn, copy(ctx), ev)
    end
  end
end

local function plural(n, word) return n .. " " .. word .. (n == 1 and "" or "s") end

local function main_loop()
  while true do
    if #handlers == 0 and active_timer_count == 0 then return end
    if #handlers > 0 and stopped_listening and active_timer_count == 0 then return end
    local t = now()
    if deadline and t >= deadline then return end
    local due = next_due()
    if due and due <= t then
      fire_due_timers()
    elseif #pending_events > 0 and #handlers > 0 then
      handle_event(table.remove(pending_events, 1))
    else
      if #handlers == 0 then pending_events = {} end
      local wait = due and (due - t) or nil
      if deadline then wait = math.min(wait or (deadline - t), deadline - t) end
      if wait and wait < 0 then wait = 0 end
      local item = poll(wait)
      if item and item.kind == "event" and #handlers > 0 then handle_event(item) end
    end
  end
end

function _fugue_main(chunk, setup_json)
  setup = decode(setup_json) or {}
  fail_fast = setup.fail_fast == true
  fugue.args = setup.args or {}
  fugue.session_id = setup.session_id
  fugue.block_id = setup.block_id
  script_ctx = { session_id = setup.session_id, block_id = setup.block_id, origin = "cli", server = "local" }
  current_ctx = script_ctx
  if setup.duration then deadline = now() + setup.duration end
  begin_unit()
  local results = { pcall(chunk) }
  end_unit()
  loading = false
  if not results[1] then return encode({ status = "error", error = tostring(results[2]) }) end
  if results[2] ~= nil then
    local text, err = encode(results[2], { indent = setup.indent })
    if not text then return encode({ status = "error", error = "cannot print the result: " .. tostring(err) }) end
    call_host("result", {}, text)
  end
  if #handlers > 0 or active_timer_count > 0 then
    local parts = {}
    local verb = #handlers > 0 and "listening" or "running"
    if #handlers > 0 then
      parts[#parts + 1] = plural(#handlers, "handler")
      if setup.all then parts[#parts + 1] = "every session"
      elseif setup.scope_label then parts[#parts + 1] = "session " .. setup.scope_label
      else parts[#parts + 1] = "every session" end
    end
    if active_timer_count > 0 then parts[#parts + 1] = plural(active_timer_count, "timer") end
    call_host("notice", { message = verb .. ": " .. table.concat(parts, ", ") .. "; Ctrl-C to stop" })
    main_loop()
  end
  return encode({ status = "ok" })
end
