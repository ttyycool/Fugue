fugue.action{name="schema_case_0",title="required-valid",args={["type"]="object",["properties"]={["value"]={["type"]="integer"}},["required"]={"value"}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f1","schema_case_0",{["value"]=1})
fugue.action{name="schema_case_1",title="required-invalid",args={["type"]="object",["properties"]={["value"]={["type"]="integer"}},["required"]={"value"}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f2","schema_case_1",{})
fugue.action{name="schema_case_2",title="type-valid",args={["type"]="object",["properties"]={["value"]={["type"]="integer"}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f3","schema_case_2",{["value"]=1})
fugue.action{name="schema_case_3",title="type-invalid",args={["type"]="object",["properties"]={["value"]={["type"]="integer"}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f4","schema_case_3",{["value"]="1"})
fugue.action{name="schema_case_4",title="range-valid",args={["type"]="object",["properties"]={["value"]={["type"]="number",["exclusiveMinimum"]=0,["maximum"]=5}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f5","schema_case_4",{["value"]=2})
fugue.action{name="schema_case_5",title="range-invalid",args={["type"]="object",["properties"]={["value"]={["type"]="number",["exclusiveMinimum"]=0,["maximum"]=5}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f6","schema_case_5",{["value"]=0})
fugue.action{name="schema_case_6",title="multiple-valid",args={["type"]="object",["properties"]={["value"]={["type"]="number",["multipleOf"]=0.25}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f7","schema_case_6",{["value"]=0.75})
fugue.action{name="schema_case_7",title="multiple-invalid",args={["type"]="object",["properties"]={["value"]={["type"]="number",["multipleOf"]=0.25}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f8","schema_case_7",{["value"]=0.3})
fugue.action{name="schema_case_8",title="enum-valid",args={["type"]="object",["properties"]={["value"]={["enum"]={"light","dark"}}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f9","schema_case_8",{["value"]="light"})
fugue.action{name="schema_case_9",title="enum-invalid",args={["type"]="object",["properties"]={["value"]={["enum"]={"light","dark"}}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f10","schema_case_9",{["value"]="auto"})
fugue.action{name="schema_case_10",title="const-valid",args={["type"]="object",["properties"]={["value"]={["const"]="fixed"}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f11","schema_case_10",{["value"]="fixed"})
fugue.action{name="schema_case_11",title="const-invalid",args={["type"]="object",["properties"]={["value"]={["const"]="fixed"}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f12","schema_case_11",{["value"]="other"})
fugue.action{name="schema_case_12",title="unicode-valid",args={["type"]="object",["properties"]={["value"]={["type"]="string",["minLength"]=2,["maxLength"]=3}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f13","schema_case_12",{["value"]="\228\189\160\229\165\189"})
fugue.action{name="schema_case_13",title="unicode-invalid",args={["type"]="object",["properties"]={["value"]={["type"]="string",["minLength"]=2,["maxLength"]=3}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f14","schema_case_13",{["value"]="\228\189\160"})
fugue.action{name="schema_case_14",title="pattern-valid",args={["type"]="object",["properties"]={["value"]={["type"]="string",["pattern"]="^[a-z]+$"}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f15","schema_case_14",{["value"]="abc"})
fugue.action{name="schema_case_15",title="pattern-invalid",args={["type"]="object",["properties"]={["value"]={["type"]="string",["pattern"]="^[a-z]+$"}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f16","schema_case_15",{["value"]="A1"})
fugue.action{name="schema_case_16",title="array-valid",args={["type"]="object",["properties"]={["value"]={["type"]="array",["items"]={["type"]="integer"},["minItems"]=1,["maxItems"]=3,["uniqueItems"]=true}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f17","schema_case_16",{["value"]={1,2}})
fugue.action{name="schema_case_17",title="array-invalid",args={["type"]="object",["properties"]={["value"]={["type"]="array",["items"]={["type"]="integer"},["minItems"]=1,["maxItems"]=3,["uniqueItems"]=true}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f18","schema_case_17",{["value"]={1,1}})
fugue.action{name="schema_case_18",title="contains-valid",args={["type"]="object",["properties"]={["value"]={["type"]="array",["contains"]={["const"]="ready"},["minContains"]=1,["maxContains"]=1}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f19","schema_case_18",{["value"]={"ready","other"}})
fugue.action{name="schema_case_19",title="contains-invalid",args={["type"]="object",["properties"]={["value"]={["type"]="array",["contains"]={["const"]="ready"},["minContains"]=1,["maxContains"]=1}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f20","schema_case_19",{["value"]={"other"}})
fugue.action{name="schema_case_20",title="tuple-valid",args={["type"]="object",["properties"]={["value"]={["type"]="array",["prefixItems"]={{["type"]="integer"},{["type"]="string"}},["items"]=false}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f21","schema_case_20",{["value"]={1,"a"}})
fugue.action{name="schema_case_21",title="tuple-invalid",args={["type"]="object",["properties"]={["value"]={["type"]="array",["prefixItems"]={{["type"]="integer"},{["type"]="string"}},["items"]=false}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f22","schema_case_21",{["value"]={1,"a",3}})
fugue.action{name="schema_case_22",title="additional-valid",args={["type"]="object",["properties"]={["value"]={["type"]="integer"}},["additionalProperties"]=false},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f23","schema_case_22",{["value"]=1})
fugue.action{name="schema_case_23",title="additional-invalid",args={["type"]="object",["properties"]={["value"]={["type"]="integer"}},["additionalProperties"]=false},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f24","schema_case_23",{["value"]=1,["extra"]=true})
fugue.action{name="schema_case_24",title="property_name-valid",args={["type"]="object",["propertyNames"]={["pattern"]="^[a-z]+$"}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f25","schema_case_24",{["valid"]=1})
fugue.action{name="schema_case_25",title="property_name-invalid",args={["type"]="object",["propertyNames"]={["pattern"]="^[a-z]+$"}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f1","schema_case_25",{["Invalid"]=1})
fugue.action{name="schema_case_26",title="pattern_property-valid",args={["type"]="object",["patternProperties"]={["^n_"]={["type"]="integer"}},["additionalProperties"]=false},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f2","schema_case_26",{["n_count"]=2})
fugue.action{name="schema_case_27",title="pattern_property-invalid",args={["type"]="object",["patternProperties"]={["^n_"]={["type"]="integer"}},["additionalProperties"]=false},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f3","schema_case_27",{["n_count"]="bad"})
fugue.action{name="schema_case_28",title="dependent-valid",args={["type"]="object",["properties"]={["first"]={["type"]="boolean"},["second"]={["type"]="string"}},["dependentRequired"]={["first"]={"second"}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f4","schema_case_28",{["first"]=true,["second"]="ok"})
fugue.action{name="schema_case_29",title="dependent-invalid",args={["type"]="object",["properties"]={["first"]={["type"]="boolean"},["second"]={["type"]="string"}},["dependentRequired"]={["first"]={"second"}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f5","schema_case_29",{["first"]=true})
fugue.action{name="schema_case_30",title="all_of-valid",args={["type"]="object",["properties"]={["value"]={["allOf"]={{["type"]="integer"},{["minimum"]=2}}}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f6","schema_case_30",{["value"]=3})
fugue.action{name="schema_case_31",title="all_of-invalid",args={["type"]="object",["properties"]={["value"]={["allOf"]={{["type"]="integer"},{["minimum"]=2}}}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f7","schema_case_31",{["value"]=1})
fugue.action{name="schema_case_32",title="one_of-valid",args={["type"]="object",["properties"]={["value"]={["oneOf"]={{["type"]="integer"},{["type"]="string"}}}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f8","schema_case_32",{["value"]="ok"})
fugue.action{name="schema_case_33",title="one_of-invalid",args={["type"]="object",["properties"]={["value"]={["oneOf"]={{["type"]="integer"},{["type"]="string"}}}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f9","schema_case_33",{["value"]=true})
fugue.action{name="schema_case_34",title="not-valid",args={["type"]="object",["properties"]={["value"]={["not"]={["const"]="blocked"}}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f10","schema_case_34",{["value"]="ok"})
fugue.action{name="schema_case_35",title="not-invalid",args={["type"]="object",["properties"]={["value"]={["not"]={["const"]="blocked"}}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f11","schema_case_35",{["value"]="blocked"})
fugue.action{name="schema_case_36",title="conditional-valid",args={["type"]="object",["properties"]={["kind"]={["type"]="string"},["value"]={}},["if"]={["properties"]={["kind"]={["const"]="count"}},["required"]={"kind"}},["then"]={["properties"]={["value"]={["type"]="integer"}}},["else"]={["properties"]={["value"]={["type"]="string"}}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f12","schema_case_36",{["kind"]="count",["value"]=2})
fugue.action{name="schema_case_37",title="conditional-invalid",args={["type"]="object",["properties"]={["kind"]={["type"]="string"},["value"]={}},["if"]={["properties"]={["kind"]={["const"]="count"}},["required"]={"kind"}},["then"]={["properties"]={["value"]={["type"]="integer"}}},["else"]={["properties"]={["value"]={["type"]="string"}}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f13","schema_case_37",{["kind"]="count",["value"]="bad"})
fugue.action{name="schema_case_38",title="reference-valid",args={["$defs"]={["count"]={["type"]="integer",["minimum"]=1}},["type"]="object",["properties"]={["value"]={["$ref"]="#/$defs/count"}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f14","schema_case_38",{["value"]=1})
fugue.action{name="schema_case_39",title="reference-invalid",args={["$defs"]={["count"]={["type"]="integer",["minimum"]=1}},["type"]="object",["properties"]={["value"]={["$ref"]="#/$defs/count"}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f15","schema_case_39",{["value"]=0})
fugue.action{name="schema_case_40",title="recursive-valid",args={["$defs"]={["node"]={["type"]="object",["properties"]={["value"]={["type"]="integer"},["next"]={["$ref"]="#/$defs/node"}}}},["$ref"]="#/$defs/node"},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f16","schema_case_40",{["value"]=1,["next"]={["value"]=2}})
fugue.action{name="schema_case_41",title="recursive-invalid",args={["$defs"]={["node"]={["type"]="object",["properties"]={["value"]={["type"]="integer"},["next"]={["$ref"]="#/$defs/node"}}}},["$ref"]="#/$defs/node"},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f17","schema_case_41",{["value"]=1,["next"]={["value"]="bad"}})
fugue.action{name="schema_case_42",title="unevaluated-valid",args={["type"]="object",["allOf"]={{["properties"]={["value"]={["type"]="integer"}}}},["unevaluatedProperties"]=false},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f18","schema_case_42",{["value"]=1})
fugue.action{name="schema_case_43",title="unevaluated-invalid",args={["type"]="object",["allOf"]={{["properties"]={["value"]={["type"]="integer"}}}},["unevaluatedProperties"]=false},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f19","schema_case_43",{["value"]=1,["extra"]=true})
fugue.action{name="schema_case_44",title="draft7-valid",args={["$schema"]="http://json-schema.org/draft-07/schema#",["type"]="object",["properties"]={["value"]={["type"]="array",["items"]={{["type"]="integer"},{["type"]="string"}},["additionalItems"]=false}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f20","schema_case_44",{["value"]={1,"ok"}})
fugue.action{name="schema_case_45",title="draft7-invalid",args={["$schema"]="http://json-schema.org/draft-07/schema#",["type"]="object",["properties"]={["value"]={["type"]="array",["items"]={{["type"]="integer"},{["type"]="string"}},["additionalItems"]=false}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f21","schema_case_45",{["value"]={1,"ok",3}})
fugue.action{name="schema_case_46",title="invalid-schema-type",args={["type"]="object",["properties"]={["value"]={["type"]="invalid"}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f22","schema_case_46",{["value"]=1})
fugue.action{name="schema_case_47",title="invalid-schema-regexp",args={["type"]="object",["properties"]={["value"]={["pattern"]="["}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f23","schema_case_47",{["value"]="ok"})
fugue.action{name="schema_case_48",title="default-annotation",args={["type"]="object",["properties"]={["value"]={["type"]="integer",["default"]="bad"}}},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f24","schema_case_48",{["value"]=1})
fugue.action{name="schema_case_49",title="external-ref",args={["$ref"]="https://example.invalid/argument.json"},run=function(ctx,args) return args end}
fugue.bind("ctrl+alt+f25","schema_case_49",{["value"]=1})
