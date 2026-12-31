-- Shared by Fugue's configuration and script runtimes. Source interpreter: Lua 5.1.5.
-- Defines _fugue_json_encode, _fugue_json_decode and _fugue_layout.

local function encode_string(v)
  return '"' .. v:gsub('[%z\1-\31\\"\127]', function(c)
    if c == '"' then return '\\"' elseif c == '\\' then return '\\\\'
    elseif c == '\n' then return '\\n' elseif c == '\r' then return '\\r' elseif c == '\t' then return '\\t'
    else return string.format('\\u%04x', c:byte()) end
  end) .. '"'
end

local function is_array(v)
  local n, count = #v, 0
  for k in pairs(v) do
    count = count + 1
    if type(k) ~= "number" or k < 1 or k > n or k ~= math.floor(k) then return false end
  end
  if count ~= n then return false end
  if n > 0 then return true end
  local meta = getmetatable(v)
  return meta ~= nil and meta.__fugue_array == true
end

local function encode(v, indent, depth, seen)
  local t = type(v)
  if t == "nil" then return "null" end
  if t == "boolean" then return v and "true" or "false" end
  if t == "number" then
    if v ~= v or v == math.huge or v == -math.huge then error("cannot encode a non-finite number", 0) end
    if v == math.floor(v) and math.abs(v) < 1e15 then return string.format("%d", v) end
    for _, digits in ipairs({ 14, 15, 16 }) do
      local text = string.format("%." .. digits .. "g", v)
      if tonumber(text) == v then return text end
    end
    return string.format("%.17g", v)
  end
  if t == "string" then return encode_string(v) end
  if t ~= "table" then error("cannot encode a " .. t, 0) end
  if seen[v] then error("cannot encode a table that contains itself", 0) end
  seen[v] = true
  local out, pad, inner = {}, "", ""
  if indent then pad = "\n" .. string.rep("  ", depth); inner = "\n" .. string.rep("  ", depth + 1) end
  local result
  if is_array(v) then
    for i = 1, #v do out[#out + 1] = inner .. encode(v[i], indent, depth + 1, seen) end
    result = #out == 0 and "[]" or "[" .. table.concat(out, ",") .. pad .. "]"
  else
    local keys = {}
    for k in pairs(v) do
      if type(k) == "number" then k = tostring(k) elseif type(k) ~= "string" then error("cannot encode a table key of type " .. type(k), 0) end
      keys[#keys + 1] = k
    end
    table.sort(keys)
    for _, k in ipairs(keys) do
      local value = v[k]; if value == nil then value = v[tonumber(k)] end
      out[#out + 1] = inner .. encode_string(k) .. (indent and ": " or ":") .. encode(value, indent, depth + 1, seen)
    end
    result = #out == 0 and "{}" or "{" .. table.concat(out, ",") .. pad .. "}"
  end
  seen[v] = nil
  return result
end

function _fugue_json_encode(value, opts)
  local indent = type(opts) == "table" and opts.indent and true or false
  local ok, result = pcall(encode, value, indent, 0, {})
  if ok then return result end
  return nil, tostring(result)
end

local function utf8char(code)
  if code < 0x80 then return string.char(code) end
  if code < 0x800 then return string.char(0xC0 + math.floor(code / 0x40), 0x80 + code % 0x40) end
  if code < 0x10000 then
    return string.char(0xE0 + math.floor(code / 0x1000), 0x80 + math.floor(code / 0x40) % 0x40, 0x80 + code % 0x40)
  end
  return string.char(0xF0 + math.floor(code / 0x40000), 0x80 + math.floor(code / 0x1000) % 0x40,
    0x80 + math.floor(code / 0x40) % 0x40, 0x80 + code % 0x40)
end

local escapes = { ['"'] = '"', ['\\'] = '\\', ['/'] = '/', b = '\b', f = '\f', n = '\n', r = '\r', t = '\t' }

local function decode(text)
  local pos = 1
  local function fail(message) error(message .. " at position " .. pos, 0) end
  local function space() pos = text:find("[^ \t\r\n]", pos) or #text + 1 end
  local value
  local function str()
    pos = pos + 1
    local parts = {}
    while true do
      local stop = text:find('["\\]', pos)
      if not stop then fail("unterminated string") end
      parts[#parts + 1] = text:sub(pos, stop - 1)
      if text:sub(pos, stop - 1):find("[%z\1-\31]") then fail("control character in string") end
      if text:sub(stop, stop) == '"' then pos = stop + 1; break end
      local c = text:sub(stop + 1, stop + 1)
      if c == "u" then
        local hex = text:sub(stop + 2, stop + 5)
        if not hex:match("^%x%x%x%x$") then pos = stop; fail("invalid \\u escape") end
        local code = tonumber(hex, 16); pos = stop + 6
        if code >= 0xD800 and code <= 0xDBFF and text:sub(pos, pos + 1) == "\\u" then
          local low = tonumber(text:sub(pos + 2, pos + 5), 16)
          if low and low >= 0xDC00 and low <= 0xDFFF then
            code = 0x10000 + (code - 0xD800) * 0x400 + (low - 0xDC00); pos = pos + 6
          end
        end
        parts[#parts + 1] = utf8char(code)
      elseif escapes[c] then
        parts[#parts + 1] = escapes[c]; pos = stop + 2
      else
        pos = stop; fail("invalid escape")
      end
    end
    return table.concat(parts)
  end
  function value()
    space()
    local c = text:sub(pos, pos)
    if c == "{" then
      pos = pos + 1; local result = {}
      space()
      if text:sub(pos, pos) == "}" then pos = pos + 1; return result end
      while true do
        space()
        if text:sub(pos, pos) ~= '"' then fail("expected a string key") end
        local key = str(); space()
        if text:sub(pos, pos) ~= ":" then fail("expected ':'") end
        pos = pos + 1
        result[key] = value(); space()
        local d = text:sub(pos, pos); pos = pos + 1
        if d == "}" then return result end
        if d ~= "," then pos = pos - 1; fail("expected ',' or '}'") end
      end
    elseif c == "[" then
      pos = pos + 1; local result = setmetatable({}, { __fugue_array = true })
      space()
      if text:sub(pos, pos) == "]" then pos = pos + 1; return result end
      while true do
        local item = value()
        if item ~= nil then result[#result + 1] = item end
        space()
        local d = text:sub(pos, pos); pos = pos + 1
        if d == "]" then return result end
        if d ~= "," then pos = pos - 1; fail("expected ',' or ']'") end
      end
    elseif c == '"' then return str()
    elseif text:sub(pos, pos + 3) == "true" then pos = pos + 4; return true
    elseif text:sub(pos, pos + 4) == "false" then pos = pos + 5; return false
    elseif text:sub(pos, pos + 3) == "null" then pos = pos + 4; return nil
    else
      local number = text:match("^-?%d+%.?%d*[eE]?[-+]?%d*", pos)
      if not number or number == "" or not tonumber(number) then fail("unexpected character") end
      pos = pos + #number
      return tonumber(number)
    end
  end
  local result = value(); space()
  if pos <= #text then fail("trailing characters") end
  return result
end

function _fugue_json_decode(text)
  if type(text) ~= "string" then return nil, "expected a string" end
  local ok, result = pcall(decode, text)
  if ok then return result end
  return nil, tostring(result)
end

-- fugue.layout: build the layout tables new_window, new_split and new_layer take.
local function node(value, name)
  if type(value) ~= "table" then error(name .. ": expected a layout table", 2) end
  return value
end
local function split(direction)
  return function(ratio, before, after)
    if type(ratio) ~= "number" or ratio <= 0 or ratio >= 1 then error("fugue.layout." .. direction .. ": ratio must be between 0 and 1", 2) end
    return { split = { direction = direction, ratio = ratio, before = node(before, "fugue.layout." .. direction), after = node(after, "fugue.layout." .. direction) } }
  end
end
_fugue_layout = {
  block = function(spec)
    spec = spec or {}
    if type(spec) ~= "table" then error("fugue.layout.block: expected a table", 2) end
    return { block = { flavor = spec.flavor or "com.superlogical.terminal.shell", options = spec.options, label = spec.label } }
  end,
  horizontal = split("horizontal"),
  vertical = split("vertical"),
}
