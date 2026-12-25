--!nonstrict
-- BreachScene: the engine's model of the map.
local Scene = require("../BreachScene")

return function(check)
	local function part(name, x, y, z, size, attrs, ry, class, children)
		return { ClassName = class or "Part", Name = name, Path = name, Attrs = attrs or {}, Children = children or {},
			Props = { CFrame = { Position = { X = x, Y = y, Z = z }, EulerXYZ = { X = 0, Y = ry or 0, Z = 0 } }, Size = { X = size[1], Y = size[2], Z = size[3] } } }
	end
	local function mission(folders)
		return { folder = function(_, n) return folders[n] and { Name = n, Children = folders[n] } or nil end }
	end
	local function near(a, b) return math.abs(a - b) < 1e-6 end
	local function localX(cf, placeholder) return Scene.CF.mul(Scene.CF.inverse(placeholder), cf)[1] end

	-- a library door: Base 5 wide, a handle 2 studs towards +X
	local model = { ClassName = "Model", Name = "DoorX", Children = { part("Base", 100, 0, 0, { 5, 7, 1 }), part("Handle", 102, 0, 0, { 0.2, 0.2, 0.2 }), part("Part0", 100, 0, 0, { 5, 7, 0.4 }) } }
	local lib = Scene.library({ Name = "Props", Children = { model } })
	check("scene: the library reads parts relative to Base, without Base", lib.DoorX ~= nil and #lib.DoorX.Parts == 2 and near(lib.DoorX.Parts[1].CF[1], 2))

	for _, ry in { 0, math.pi / 2, 2.2 } do
		local s = Scene.build(mission({ Props = { part("DoorX", 10, 3, 4, { 10, 7, 1 }, { DoubleDoor = true }, ry) } }), { library = lib })
		local holder = Scene.CF.fromEuler(10, 3, 4, 0, ry, 0)
		local handles, panels = {}, {}
		for _, p in s.Parts do
			if p.Name == "Handle" then table.insert(handles, localX(p.CF, holder)) else table.insert(panels, localX(p.CF, holder)) end
		end
		table.sort(handles)
		table.sort(panels)
		check("scene: a double door is two leaves at -2.5 and +2.5 whatever its yaw", #panels == 2 and near(panels[1], -2.5) and near(panels[2], 2.5), ry)
		check("scene: the second leaf is turned: the handles mirror each other", #handles == 2 and near(handles[1], -4.5) and near(handles[2], 4.5), tostring(handles[1]) .. " " .. tostring(handles[2]))
		check("scene: a door reports two transforms and is flagged as a door", #s.Props == 1 and #s.Props[1].Transforms == 2 and s.Props[1].Door == true)
	end

	local s = Scene.build(mission({ Props = { part("DoorX", 0, 0, 0, { 5, 7, 1 }, { Color0 = "Red" }), part("Ghost", 0, 0, 0, { 1, 1, 1 }) } }), { library = lib, colors = { Red = { Type = "Color3", R = 255, G = 0, B = 0 } } })
	local red = false
	for _, p in s.Parts do if p.Name == "Part0" then red = p.Color[1] == 1 and p.Color[2] == 0 end end
	check("scene: Color0 tints the model's Part0 through the mission's colour table", red)
	check("scene: a placeholder with no model is counted, not drawn", s.Missing.Ghost == 1 and #s.Props == 1)

	local bare = Scene.build(mission({ Props = { part("DoorX", 0, 0, 0, { 5, 7, 1 }), part("Ladder", 0, 0, 0, { 3, 10, 1 }) } }), {})
	check("scene: without a library a host still gets every placeholder's transform", #bare.Props == 1 and #bare.Props[1].Transforms == 1)
	check("scene: scalable props are generated from the placeholder, no library needed", bare.Stats.Generated == 1 and #bare.Parts > 10)
	for _, name in { "GarageDoor", "Window", "ClimbablePipe", "DecorativePipe", "DecorativeVent", "ScalablePlanter", "ScalableWallPlanter", "ThinBush" } do
		local g = Scene.build(mission({ Props = { part(name, 0, 0, 0, { 2, 8, 6 }, { BendTop = 1, BendBottom = 2 }) } }), {})
		check("scene: " .. name .. " generates parts", #g.Parts >= 1)
	end

	local geo = Scene.build(mission({ Geometry = { part("Wall", 1, 2, 3, { 4, 5, 6 }), part("Ramp", 0, 0, 0, { 1, 1, 1 }, nil, 0, "WedgePart") },
		Glass = { part("Pane", 0, 0, 0, { 1, 1, 1 }) }, Barrier = { part("B", 0, 0, 0, { 1, 1, 1 }) } }), {})
	check("scene: geometry, glass and barriers come out with their layers and shapes", #geo.Parts == 4 and geo.Parts[2].Shape == "Wedge" and geo.Parts[3].Layer == "Glass" and geo.Parts[4].Transparency == 1)
end
