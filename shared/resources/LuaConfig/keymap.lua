-- Fugue's local Lua configuration adapter. Source interpreter: Lua 5.1.5.
local entries, removals, options, callbacks, actions, diagnostics = {}, {}, {}, {}, {}, {}
local loading, depth, queued, activeAction = true, 0, {}, false
local revision=0
local inspections=setmetatable({}, {__mode="k"})
local function source()
  local info = debug.getinfo(3, "Sl") or {}
  return (info.source or "configuration"):gsub("^@", "") .. ":" .. (info.currentline or 0)
end
local function diagnostic(name, message, location, severity)
  diagnostics[#diagnostics+1] = {severity=severity or "error", message=(name and (name .. ": ") or "") .. message, source=location}
end
local function array(t) return setmetatable(t, {__fugue_array=true}) end
local function json(v, seen)
  local t=type(v)
  if t=="nil" then return "null" end
  if t=="boolean" then return v and "true" or "false" end
  if t=="number" then if v~=v or v==math.huge or v==-math.huge then error("non-finite number") end; return tostring(v) end
  if t=="string" then
    return '"' .. v:gsub('[%z\1-\31\\"]',function(c)
      if c=='"' then return '\\"' elseif c=='\\' then return '\\\\' else return string.format('\\u%04x',c:byte()) end
    end) .. '"'
  end
  if t~="table" then error("cannot encode " .. t) end
  seen=seen or {};if seen[v] then error("cyclic table") end;seen[v]=true
  local n, count, isArray=#v,0,true
  for k in pairs(v) do count=count+1;if type(k)~="number" or k<1 or k>n or k~=math.floor(k) then isArray=false end end
  isArray=isArray and count==n and (n>0 or (getmetatable(v) or {}).__fugue_array==true)
  local out={}
  if isArray then for i=1,n do out[#out+1]=json(v[i],seen) end
  else for k,value in pairs(v) do if type(k)~="string" then error("object keys must be strings") end;out[#out+1]=json(k)..":"..json(value,seen) end;table.sort(out) end
  seen[v]=nil;return (isArray and "[" or "{")..table.concat(out,",")..(isArray and "]" or "}")
end
local function split(key)
  local mode, rest=key:match("^([a-z0-9_-]+)/(.+)$")
  return mode,rest or key
end
local function normalized(key, name, location)
  if type(key)~="string" then diagnostic(name,"expected a string, got "..type(key),location);return nil end
  local result,err=_fugue_key(key)
  if not result then diagnostic(nil,err,location) end
  return result
end
local function jsonTable(value, name, location)
  if value~=nil and type(value)~="table" then diagnostic(name,"expected an arguments table",location);return false end
  local ok,err=pcall(json,value)
  if not ok then diagnostic(nil,err,location) end
  return ok
end
fugue={}
function fugue.bind(key, target, args)
  local location=source();key=normalized(key,"fugue.bind",location);if not key then return end
  local mode,key=split(key)
  if type(target)~="string" and type(target)~="function" then diagnostic("fugue.bind","expected an action name or function",location);return end
  if not loading and type(target)~="function" then error("named bindings are only available while loading",0) end
  if type(target)=="function" and mode then diagnostic("fugue.bind","function bindings cannot belong to a mode",location);return end
  if not jsonTable(args,"fugue.bind",location) then return end
  local entry={key=key,mode=mode,args=args,source=location}
  if type(target)=="function" then callbacks[#callbacks+1]=target;entry.callback=#callbacks
  else entry.action=target end
  entries[#entries+1]=entry;revision=revision+1
end
function fugue.bindings(filter)
  if not loading then error("fugue.bindings is only available while loading",0) end
  local result={};filter=filter or {}
  for _,b in ipairs(entries) do
    if (not filter.key or filter.key==b.key) and (not filter.mode or filter.mode==b.mode) and (not filter.action or filter.action==b.action) then
      local item={key=b.key,mode=b.mode,action=b.action,fn=b.callback and callbacks[b.callback],args=b.args,source=b.source}
      inspections[item]=b;result[#result+1]=item
    end
  end
  return result
end
function fugue.unbind(key,target)
  local location=source()
  if type(key)=="table" and inspections[key] then
    for i,b in ipairs(entries) do if b==inspections[key] then table.remove(entries,i);revision=revision+1;return 1 end end;return 0
  end
  if type(key)=="table" and type(key.mode)=="string" and not key.key then
    local name=key.mode
    if not name:match("^[a-z0-9_-]+$") or name=="root" then diagnostic("fugue.unbind","invalid mode",location);return 0 end
    local count=0
    for i=#entries,1,-1 do if entries[i].mode==name then table.remove(entries,i);count=count+1 end end
    for i=#removals,1,-1 do if removals[i].mode==name then table.remove(removals,i) end end
    options[name]=nil;removals[#removals+1]={key="",mode=name,source=location};revision=revision+1;return count
  end
  key=normalized(key,"fugue.unbind",location);if not key then return 0 end
  if target~=nil and type(target)~="string" and type(target)~="function" then diagnostic("fugue.unbind","expected an action name or function",location);return 0 end
  if not loading and type(target)~="function" then error("named removals are only available while loading",0) end
  local mode,key=split(key);local count=0
  for i=#entries,1,-1 do local b=entries[i]
    if b.key==key and b.mode==mode and (target==nil or target==b.action or (b.callback and target==callbacks[b.callback])) then table.remove(entries,i);count=count+1 end
  end
  if type(target)~="function" then removals[#removals+1]={key=key,mode=mode,action=target,source=location} end
  if count>0 or type(target)~="function" then revision=revision+1 end
  return count
end
function fugue.mode(name,value)
  local location=source();value=value or {}
  if not loading then error("fugue.mode is only available while loading",0) end
  if type(name)~="string" or not name:match("^[a-z0-9_-]+$") or name=="root" then diagnostic("fugue.mode","invalid mode",location);return end
  if type(value)~="table" or (value.exclusive~=nil and type(value.exclusive)~="boolean") then diagnostic("fugue.mode","exclusive must be a boolean",location);return end
  options[name]={name=name,exclusive=value.exclusive or false,source=location};revision=revision+1
end
local function collectModes()
  local all={};for name,item in pairs(options) do all[name]=item end
  for _,b in ipairs(entries) do if b.mode and not all[b.mode] then all[b.mode]={name=b.mode,exclusive=false,source=b.source} end end
  for _,r in ipairs(removals) do if r.mode and r.key~="" and not r.action and not all[r.mode] then all[r.mode]={name=r.mode,exclusive=false,source=r.source} end end
  local result={};for _,item in pairs(all) do result[#result+1]=item end;table.sort(result,function(a,b)return a.name<b.name end);return result
end
function fugue.modes()
  if not loading then error("fugue.modes is only available while loading",0) end
  return collectModes()
end
local function actionArgs(value,location)
  if value==nil then return nil end
  if type(value)~="table" then diagnostic("fugue.action",'field "args": expected a table, got '..type(value),location);return nil end
  -- Tables without a type field use the shorthand argument list.
  if value.type~=nil then return value end
  local properties,required={},{}
  local names={};for name in pairs(value) do names[#names+1]=name end
  table.sort(names,function(a,b)return tostring(a)<tostring(b)end)
  for _,name in ipairs(names) do
    local kind=value[name]
    if type(name)~="string" then diagnostic("fugue.action",'field "args": argument names must be strings',location);return nil end
    if type(kind)~="string" then diagnostic("fugue.action",'field "args": shorthand type for "'..name..'" must be a string, got '..type(kind),location);return nil end
    local optional=kind:sub(-1)=="?";local base=optional and kind:sub(1,-2) or kind
    if base~="string" and base~="integer" and base~="number" and base~="boolean" and base~="object" and base~="array" and base~="any" then
      diagnostic("fugue.action",'field "args": unknown shorthand type "'..kind..'" for "'..name..'"',location);return nil
    end
    properties[name]=base=="any" and {} or {type=base}
    if not optional then required[#required+1]=name end
  end
  local result={type="object",properties=properties,additionalProperties=false}
  if #required>0 then result.required=array(required) end
  return result
end
function fugue.action(item)
  local location=source()
  if not loading then error("fugue.action is only available while loading",0) end
  if type(item)~="table" or type(item.name)~="string" or not item.name:match("^[a-z0-9_]+$") or type(item.title)~="string" or type(item.run)~="function" then diagnostic("fugue.action","expected name, title and run",location);return end
  for _,field in ipairs({"description","category","keywords"}) do if item[field]~=nil and type(item[field])~="string" then diagnostic("fugue.action",field.." must be a string",location);return end end
  if item.repeats~=nil and type(item.repeats)~="boolean" then diagnostic("fugue.action","repeats must be a boolean",location);return end
  local args=actionArgs(item.args,location)
  if item.args~=nil and args==nil then return end
  if not jsonTable(args,"fugue.action",location) then return end
  for _,old in ipairs(actions) do if old.name==item.name then diagnostic("fugue.action","replaces action "..item.name,location,"warning") end end
  callbacks[#callbacks+1]=item.run
  local value={name=item.name,title=item.title,description=item.description,category=item.category or "Actions",keywords=item.keywords,args=args,repeats=item.repeats or false,callback=#callbacks,source=location}
  for i=#actions,1,-1 do if actions[i].name==item.name then table.remove(actions,i) end end
  actions[#actions+1]=value;revision=revision+1
end
local context={}
fugue.client={queue=function(name,args)
  if loading or not activeAction then error("fugue.client.queue is available inside actions",0) end
  if type(name)~="string" or not jsonTable(args,"fugue.client.queue","action") then error("invalid queued action",0) end
  queued[#queued+1]={action=name,args=args}
end}
function fugue.invoke(name,args)
  if loading then diagnostic("fugue.invoke","not available while loading",source(),"warning");return nil,"not available while loading" end
  if depth>=16 then return nil,"action nesting limit exceeded" end
  for _,item in ipairs(actions) do if item.name==name then
    depth=depth+1;local previous=activeAction;activeAction=true;local before=#queued
    local ok,result=pcall(callbacks[item.callback],context,args or {})
    activeAction=previous;depth=depth-1
    if ok then return result else for i=#queued,before+1,-1 do queued[i]=nil end;return nil,tostring(result) end
  end end
  return nil,"unknown action "..tostring(name)
end
fugue.json={encode=_fugue_json_encode,decode=_fugue_json_decode}
fugue.layout=_fugue_layout
function fugue.on(event,fn)
  if loading then diagnostic("fugue.on","event handlers run only in scripts started with fugue do; this handler is never called",source(),"warning");return end
  error("fugue.on is only available in scripts started with fugue do",0)
end
-- Bound functions and actions reach the running app through _fugue_host, as
-- scripts do: fugue.call, fugue.session.*, fugue.block.call and fugue.exec. These calls
-- fail while the configuration file loads.
local host=_fugue_host;_fugue_host=nil
local function callHost(op,payload,data)
  local text,err=_fugue_json_encode(payload or {})
  if not text then return nil,err end
  local ok,reply,raw=pcall(host,op,text,data)
  if not ok then return nil,tostring(reply) end
  return _fugue_json_decode(reply or "{}") or {},raw
end
function fugue.call(method,args)
  if loading then diagnostic("fugue.call","not available while loading",source(),"warning");return nil,"not available while loading" end
  if type(method)~="string" then return nil,"method must be a string" end
  if args~=nil and type(args)~="table" then return nil,"args must be a table" end
  if not host then return nil,"fugue.call is unavailable" end
  local payload={}
  for k,v in pairs(args or {}) do payload[k]=v end
  if method:match("^session%.") and method~="session.list" and method~="session.help" and payload.session_id==nil then payload.session_id=context.session_id end
  local reply,err=callHost("call",{method=method,args=payload})
  if not reply then return nil,err end
  if reply.ok then return reply.result end
  return nil,reply.error or "call failed"
end
fugue.session=setmetatable({},{__index=function(_,method)
  if type(method)=="string" then return function(args) return fugue.call("session."..method,args) end end
end})
fugue.block={call=function(creator,method,args)
  if type(creator)~="string" or type(method)~="string" then return nil,"fugue.block.call: expected creator and method names" end
  if creator=="terminal" then creator="com.superlogical.terminal" end
  local payload={};for k,v in pairs(args or {}) do payload[k]=v end
  if payload.block_id==nil then payload.block_id=context.block_id end
  if payload.block_id==nil then return nil,"fugue.block.call: no block; pass block_id" end
  return fugue.call(creator.."."..method,payload)
end}
fugue.exec=setmetatable({start=function() return nil,"fugue.exec.start is only available in scripts started with fugue do; use fugue.exec" end},{__call=function(_,argv,opts)
  if type(argv)~="table" or #argv==0 then return nil,"fugue.exec: expected a list with the program and its arguments" end
  for i=1,#argv do if type(argv[i])~="string" then return nil,"fugue.exec: every argument must be a string" end end
  opts=opts or {}
  if type(opts)~="table" then return nil,"fugue.exec: options must be a table" end
  if not host then return nil,"fugue.exec is unavailable" end
  local payload={argv=argv,cwd=opts.cwd,clear_env=opts.clear_env==true,timeout=opts.timeout}
  local env,removed={},{}
  for k,v in pairs(opts.env or {}) do if v==false then removed[#removed+1]=tostring(k) else env[tostring(k)]=tostring(v) end end
  payload.env,payload.unset=env,array(removed)
  payload.stdout=opts.stdout==false and "discard" or "capture"
  payload.stderr=opts.stderr==false and "discard" or "capture"
  local data;if type(opts.stdin)=="string" then payload.stdin="data";data=opts.stdin else payload.stdin="null" end
  local reply,raw=callHost("exec",payload,data)
  if not reply then return nil,raw end
  if not reply.ok then return nil,reply.error or "fugue.exec failed" end
  local r=reply.result or {};raw=raw or ""
  local n=reply.stdout_length or 0
  r.stdout,r.stderr=raw:sub(1,n),raw:sub(n+1)
  if reply.discard_stdout then r.stdout="" end
  if reply.discard_stderr then r.stderr="" end
  return r
end})
fugue.log=function(level,message) diagnostic("fugue.log",tostring(message or level),"configuration","info") end
local function document()
  return {format="fugue-file-keymap-v1",bindings=array(entries),removals=array(removals),modes=array(collectModes()),actions=array(actions),diagnostics=array(diagnostics)}
end
function _fugue_finish()
  loading=false;return json(document())
end
function _fugue_call(id,ctx,args,event,isAction)
  if not callbacks[id] then error("unknown Lua callback",0) end
  local before=revision
  queued={};context=ctx or {};activeAction=isAction
  local ok,value=pcall(callbacks[id],context,isAction and (args or {}) or (event or {}))
  activeAction=false
  if not ok then queued={} end
  local result;if ok then result=value end
  return json({handled=not ok or isAction or value==true,queued=array(queued),result=result,error=not ok and tostring(value) or nil,updated=revision~=before and document() or nil})
end
