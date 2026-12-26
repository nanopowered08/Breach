--!nonstrict
-- M12: compressed export and the Studio-tree conversion.
local Codec = require("../BreachCodec")
local Encode = require("../BreachEncode")
local Compress = require("../BreachZstdCompress")
local Zstd = require("../BreachZstd")
local Setup = require("../BreachSetup")

return function(check)
	local function node(class, name, children, props)
		return { ClassName = class, Name = name, Children = children or {}, Attrs = {}, Props = props or {}, Value = props and props.Value }
	end
	local source = 'return { Colors = { Red = Color3.fromRGB(255, 0, 0) }, Title = "a \\"b\\"", List = { 1, 2 } }'
	local parts = {}
	for i = 1, 200 do
		parts[i] = node("Part", "Wall", nil, { CFrame = { Position = { X = i, Y = 0, Z = 0 }, EulerXYZ = { X = 0, Y = 0, Z = 0 } }, Size = { X = 1, Y = 1, Z = 1 }, Color = { R = 1, G = 1, B = 1 }, Material = "Plastic", Transparency = 0 })
	end
	local root = node("Folder", "DebugMission", { node("Folder", "Geometry", parts), node("ModuleScript", "MissionSetup", nil, { Source = source }) })
	local ready = Encode.prepare(root, (Setup.parse(source)))
	check("m12: prepare swaps the ModuleScript for the two StringValues and leaves the input alone", ready.Children[2].Name == "TableMissionSetup" and ready.Children[3].Name == "StringMissionSetup" and root.Children[2].Name == "MissionSetup")
	check("m12: setup JSON, colours as 0..1 triples", ready.Children[2].Props.Value == '{"Colors":{"Red":[1,0,0]},"List":[1,2],"Title":"a \\"b\\""}', ready.Children[2].Props.Value)
	local plain = Encode.encodeString(ready, {})
	local packed = Encode.encodeString(ready, { Compress = Compress.compress })
	check("m12: a compressed code is smaller", packed ~= nil and #packed < #plain / 2)
	local back = packed and Codec.decode(packed, { zstdDecompress = Zstd.decompress })
	check("m12: and decodes back with its setup", back ~= nil and back.SetupSource == source and back.Setup.Colors.Red.R == 1, back and back.SetupSource)

	local calls = 0
	local function yield() calls += 1 end
	local again = Codec.decode(packed, { zstdDecompress = function(b) return Zstd.decompress(b, nil, yield) end, yield = yield })
	check("async: decoding with a yield gives the same mission and does yield", again ~= nil and #again.Root.Children == #back.Root.Children and calls >= 3, calls)
	local co = coroutine.create(function()
		return Codec.decode(packed, { zstdDecompress = function(b) return Zstd.decompress(b, nil, coroutine.yield) end, yield = coroutine.yield })
	end)
	local resumes, ok, result = 0, true, nil
	while ok and coroutine.status(co) ~= "dead" do
		ok, result = coroutine.resume(co)
		resumes += 1
	end
	check("async: the decoder can really be suspended and resumed", ok and resumes > 1 and result ~= nil and result.SetupSource == source, resumes)
	local now, waited = 0, 0
	local Core = require("../../wrapper/BreachRoblox/Core")
	local breathe = Core.frameBudget(function() waited += 1 end, function() return now end, 0.008)
	breathe()
	now = 0.009
	breathe()
	breathe()
	check("async: the frame budget waits only once the budget is spent", waited == 1, waited)
end
