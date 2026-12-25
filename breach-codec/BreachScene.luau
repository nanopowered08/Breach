--!nonstrict
--[==[
	BreachScene: the engine's model of what a mission looks like. Pure Luau, no host APIs.

	    local lib = Scene.library(propsRoot)                       -- optional: a tree of the prop library (Props.rbxm)
	    local scene = Scene.build(mission, { library = lib, colors = setup and setup.Colors })
	    scene.Parts  -- every solid: { Shape, CF, Size, Color, Material, Transparency, Collide, Layer, Source, Condition?, Mesh? }
	    scene.Props  -- every modelled placeholder: { Name, Model, Path, Attrs, Door, Transforms = { CF, ... }, Tint }
	    scene.Missing -- placeholder name -> count, for names with no model and no generator (logic markers included)

	CF is 12 numbers { x,y,z, r00,r01,r02, r10,r11,r12, r20,r21,r22 } (the order of Roblox CFrame:GetComponents()).
	With a library, Parts holds the prop parts too. A host that clones real models instead uses Props.Transforms (the CFrame
	that the model's `Base` must take) and skips Parts with Layer "Prop" / "Door".

	Placement rules were checked against the Prop Preview tool of InfiltrationEngine-Custom-Missions (behaviour reference):
	the model's Base takes the placeholder's CFrame; a DoubleDoor is the model (without Base) twice, at (+2.5,0,0) in the
	placeholder's frame and the same turned 180 degrees about Y.
]==]
local Scene = {}
Scene.VERSION = "0.1.0"

------------------------------------------------------------------------------------------------ CFrame as 12 numbers
local function fromEuler(px, py, pz, rx, ry, rz)
	local cx, sx, cy, sy, cz, sz = math.cos(rx), math.sin(rx), math.cos(ry), math.sin(ry), math.cos(rz), math.sin(rz)
	return { px, py, pz,
		cy * cz, -cy * sz, sy,
		cx * sz + sx * sy * cz, cx * cz - sx * sy * sz, -sx * cy,
		sx * sz - cx * sy * cz, sx * cz + cx * sy * sz, cx * cy }
end
local function at(x, y, z) return { x, y, z, 1, 0, 0, 0, 1, 0, 0, 0, 1 } end
local function ang(rx, ry, rz) return fromEuler(0, 0, 0, rx or 0, ry or 0, rz or 0) end
local function mul(a, b)
	local out = {
		a[1] + a[4] * b[1] + a[5] * b[2] + a[6] * b[3],
		a[2] + a[7] * b[1] + a[8] * b[2] + a[9] * b[3],
		a[3] + a[10] * b[1] + a[11] * b[2] + a[12] * b[3],
	}
	for row = 0, 2 do
		for col = 0, 2 do
			out[4 + row * 3 + col] = a[4 + row * 3] * b[4 + col] + a[5 + row * 3] * b[7 + col] + a[6 + row * 3] * b[10 + col]
		end
	end
	return out
end
local function inverse(a)
	local x, y, z = a[1], a[2], a[3]
	return { -(a[4] * x + a[7] * y + a[10] * z), -(a[5] * x + a[8] * y + a[11] * z), -(a[6] * x + a[9] * y + a[12] * z),
		a[4], a[7], a[10], a[5], a[8], a[11], a[6], a[9], a[12] }
end
Scene.CF = { fromEuler = fromEuler, mul = mul, inverse = inverse, at = at, angles = ang }

local function cfOf(node)
	local cf = node.Props and node.Props.CFrame
	if type(cf) ~= "table" or type(cf.Position) ~= "table" then return nil end
	local p, e = cf.Position, cf.EulerXYZ or {}
	return fromEuler(p.X or 0, p.Y or 0, p.Z or 0, e.X or 0, e.Y or 0, e.Z or 0)
end

local function sizeOf(node)
	local s = node.Props and node.Props.Size
	if type(s) ~= "table" then return nil end
	return { s.X or 0, s.Y or 0, s.Z or 0 }
end

local function rgb(c, default)
	if type(c) ~= "table" then return default end
	if c.Type == "Color3" then return { c.R / 255, c.G / 255, c.B / 255 } end -- BreachSetup's colours are 0..255
	return { c.R or c.r or c[1] or 0, c.G or c.g or c[2] or 0, c.B or c.b or c[3] or 0 }
end

local SOLID = { Part = "Block", WedgePart = "Wedge", CornerWedgePart = "CornerWedge", MeshPart = "Mesh", UnionOperation = "Block",
	TrussPart = "Block", Seat = "Block", SpawnLocation = "Block" }
local DEFAULT_COLOR = { 0.639, 0.635, 0.647 }

local function solid(node, cf, layer, source)
	local props, size = node.Props or {}, sizeOf(node)
	local shape = SOLID[node.ClassName]
	if not shape or not cf or not size then return nil end
	if props.Shape == "Ball" or props.Shape == "Cylinder" then shape = props.Shape end
	return { Shape = shape, CF = cf, Size = size, Color = rgb(props.Color, DEFAULT_COLOR), Material = props.Material or "Plastic",
		Transparency = props.Transparency or 0, Collide = props.CanCollide ~= false, Layer = layer, Source = source or node.Path, Name = node.Name }
end

------------------------------------------------------------------------------------------------ the prop library
local function findDeep(node, name)
	for _, c in ipairs(node.Children or {}) do
		if c.Name == name then return c end
	end
	for _, c in ipairs(node.Children or {}) do
		local f = findDeep(c, name)
		if f then return f end
	end
	return nil
end

-- One library model: its parts, each relative to Base.
local function readModel(model)
	local base = findDeep(model, "Base")
	local baseCF = base and cfOf(base)
	if not baseCF then return nil end
	local inv = inverse(baseCF)
	local entry = { BaseSize = sizeOf(base), Parts = {} }
	local function walk(node)
		for _, c in ipairs(node.Children or {}) do
			local cf = c ~= base and cfOf(c)
			local p = cf and solid(c, mul(inv, cf), "Prop", c.Name)
			if p then entry.Parts[#entry.Parts + 1] = p end
			walk(c)
		end
	end
	walk(model)
	return entry
end

-- `root`: the library tree (the Props.rbxm root, its `Props` folder, or a mission's CustomProps folder).
function Scene.library(root, into)
	local lib = into or {}
	if not root then return lib end
	local folder = root.Name == "Props" and root or findDeep(root, "Props") or root
	local function walk(node)
		for _, c in ipairs(node.Children or {}) do
			if c.ClassName == "Model" then
				local entry = readModel(c)
				if entry then lib[c.Name] = entry end
			elseif c.ClassName == "Folder" then
				walk(c)
			end
		end
	end
	walk(folder)
	return lib
end

------------------------------------------------------------------------------------------------ scalable props (generated)
local G = {}
local function add(out, base, offset, size, o)
	o = o or {}
	local cf = mul(base, at(offset[1], offset[2], offset[3]))
	if o.turn then cf = mul(cf, o.turn) end
	out[#out + 1] = { Shape = o.shape or "Block", CF = cf, Size = size, Color = o.color or DEFAULT_COLOR, Material = o.material or "Metal",
		Transparency = o.transparency or 0, Collide = o.collide ~= false, Name = o.name or "Part0", Mesh = o.mesh }
end

local function pipe(out, cf, size, attrs, name)
	local height, d = size[2], size[1]
	local base = mul(mul(cf, at(0, -height / 2, 0)), ang(0, 0, math.pi / 2)) -- local X is now "up"
	local ringD, len = d + 0.1, height
	if attrs.BendTop or name == "ClimbablePipe" then
		len = height - d / 2
		add(out, base, { len, 0, 0 }, { d, d, d }, { shape = "Ball", collide = false })
		add(out, base, { len, 0, -d / 2 }, { d, d, d }, { shape = "Cylinder", turn = ang(0, math.pi / 2, 0) })
	end
	add(out, base, { len / 2, 0, 0 }, { len, d, d }, { shape = "Cylinder" })
	local space = math.max(attrs.RingSpace or 5, 0.2)
	local count = math.floor((len - 2) / space)
	for i = 0, count do
		local h = len / 2 + (i - count / 2) * space
		add(out, base, { h, 0, 0 }, { 0.2, ringD, ringD }, { shape = "Cylinder" })
		add(out, base, { h, 0, -ringD / 2 }, { 0.2, ringD, 0.2 }, { collide = false })
	end
end
G.DecorativePipe, G.ClimbablePipe = pipe, pipe

function G.DecorativeVent(out, cf, size, attrs)
	local X, Y, Z = size[1], size[2], size[3]
	local base = mul(cf, at(0, -Y / 2, 0))
	local bottom, top = 0, Y
	local function wedge(turn, offset, s) add(out, mul(base, turn), offset, s, { shape = "Wedge", collide = false }) end
	local bt = attrs.BendTop
	if bt == 1 then
		local b = Z / 2; top = top - b
		add(out, base, { 0, top + b / 2, -b / 2 }, { X, b, b })
		wedge(ang(0, math.pi, 0), { 0, top + b / 2, -b / 2 }, { X, b, b })
	elseif bt == 2 or bt == 3 then
		local b, dir = X / 2, bt == 2 and 1 or -1; top = top - b
		add(out, base, { dir * b / 2, top + b / 2, 0 }, { b, b, Z })
		wedge(ang(0, dir * math.pi / 2, 0), { 0, top + b / 2, -b / 2 }, { Z, b, b })
	end
	local bb = attrs.BendBottom
	if bb == 1 then
		local b = Z / 2; bottom = bottom + b
		add(out, base, { 0, b / 2, -b / 2 }, { X, b, b })
		wedge(ang(math.pi, 0, 0), { 0, -b / 2, -b / 2 }, { X, b, b })
	elseif bb == 2 or bb == 3 then
		local b, dir = X / 2, bb == 2 and 1 or -1; bottom = bottom + b
		add(out, base, { dir * b / 2, b / 2, 0 }, { b, b, Z })
		wedge(ang(math.pi, dir * math.pi / 2, 0), { 0, -b / 2, -b / 2 }, { Z, b, b })
	end
	add(out, base, { 0, (top + bottom) / 2, 0 }, { X, top - bottom, Z })
	local depth, space = attrs.RingDepth or 0, math.max(attrs.RingSpace or 5, 0.2)
	local rings = math.floor((top - bottom) / space)
	local start = (top - bottom - rings * space) / 2 + bottom
	for i = 0, rings do
		local h = start + i * space
		add(out, base, { 0, h, Z / 2 }, { X + 0.2, 0.3, 0.2 })
		add(out, base, { X / 2, h, -depth / 2 - 0.1 }, { 0.2, 0.3, Z + depth })
		add(out, base, { -X / 2, h, -depth / 2 - 0.1 }, { 0.2, 0.3, Z + depth })
	end
end

function G.GarageDoor(out, cf, size)
	local base = mul(cf, at(0, -size[2] / 2, 0))
	for row = 0, math.floor(size[2]) do
		add(out, base, { 0, row + 0.4, 0 }, { 0.3, 0.8, size[3] }, { material = "DiamondPlate" })
		add(out, base, { 0, row + 0.9, 0 }, { 0.2, 0.2, size[3] }, { name = "Part1" })
	end
end

function G.Ladder(out, cf, size)
	local pole, ph, rung, depth = 0.3, 1, 0.2, 2
	local X, Y, Z = size[1], size[2], size[3]
	local c = mul(cf, at(0, 0, (Z - pole) / 2))
	local o = { collide = false }
	for _, x in ipairs({ (X - pole) / 2, -(X - pole) / 2 }) do
		add(out, c, { x, ph / 2, 0 }, { pole, Y + ph, pole }, o)
		add(out, c, { x, (Y + ph) / 2, -depth + pole }, { pole, ph, pole }, o)
		add(out, c, { x, (Y - pole) / 2 + ph, -(depth - pole) / 2 }, { pole, pole, depth - 2 * pole }, o)
	end
	for y = (Y - rung) / 2, -(Y - 2) / 2, -0.7 do
		add(out, c, { 0, y, 0 }, { X - pole, rung, rung }, o)
	end
end

function G.ThinBush(out, cf, size)
	local X, Y, Z = size[1], size[2], size[3]
	local dist = Z - X
	local cuts = math.max(math.ceil(dist / 1.2), 1)
	for i = 0, cuts do
		local f = ((i * 37) % 11) / 11 - 0.5 -- a fixed wobble; the real tool uses noise on the position [P]
		local h = Y * (1 + f * 0.2)
		add(out, cf, { 0, h * 0.15, -dist / 2 + (i / cuts) * dist }, { X * 0.5, h, X * 0.5 },
			{ shape = "Mesh", color = { 0, 1, 0 }, material = "Plastic", collide = false, name = "Bush", transparency = 0.05,
				mesh = { MeshId = "rbxassetid://1091940", TextureId = "rbxassetid://140397573" }, turn = ang(0, f * 10, 0) })
	end
end

local function planter(rail, open)
	return function(out, cf, size, attrs)
		local X, Y, Z = size[1], size[2], size[3]
		local h, half, railH = Y + 0.1, rail / 2, 0.1
		local b = mul(cf, at(0, railH / 2, 0))
		local o = { material = "SmoothPlastic" }
		local turned = { material = "SmoothPlastic", turn = ang(0, math.pi / 2, 0) }
		if open then -- wall planter: no side against the wall (+X)
			add(out, b, { half, 0, Z / 2 - half }, { X - rail, h, rail }, o)
			add(out, b, { half, 0, -Z / 2 + half }, { X - rail, h, rail }, o)
			add(out, b, { -X / 2 + half, 0, 0 }, { Z, h, rail }, turned)
			add(out, b, { half, -Y / 2 + half, 0 }, { Z - 2 * rail, rail, X - rail }, turned)
			add(out, b, { half, 0, 0 }, { X - rail, h - 2 * railH, Z - 2 * rail }, { material = "Pebble", name = "Part1" })
		else
			add(out, b, { 0, 0, Z / 2 - half }, { X - 2 * rail, h, rail }, o)
			add(out, b, { 0, 0, -Z / 2 + half }, { X - 2 * rail, h, rail }, o)
			add(out, b, { X / 2 - half, 0, 0 }, { Z, h, rail }, turned)
			add(out, b, { -X / 2 + half, 0, 0 }, { Z, h, rail }, turned)
			add(out, b, { 0, 0, 0 }, { X - 2 * rail, h - 2 * railH, Z - 2 * rail }, { material = "Pebble", name = "Part1" })
		end
		local ph, pw = attrs.PlantHeight or 3, attrs.PlantWidth or 0
		if ph > 0 then
			G.ThinBush(out, mul(cf, at(0, Y / 2 + ph / 2, 0)), { X + pw, ph, Z + pw })
		end
	end
end
G.ScalablePlanter, G.ScalableWallPlanter = planter(0.4, false), planter(0.2, true)

function G.Window(out, cf, size) -- no generator in the tools: a pane the size of the placeholder [P]
	add(out, cf, { 0, 0, 0 }, size, { material = "Glass", color = { 0.66, 0.8, 0.9 }, transparency = 0.6 })
end
Scene.Generators = G

------------------------------------------------------------------------------------------------ tint: Color0.. / Material0..
local function tintOf(attrs, colors)
	local tint, i = {}, 0
	while true do
		local c = attrs["Color" .. i]
		if c == nil or c == "" then break end
		if type(c) == "string" then c = colors and colors[c] end
		local m = attrs["Material" .. i]
		tint["Part" .. i] = { Color = c and rgb(c), Material = (m ~= "" and m) or nil }
		i += 1
	end
	return tint
end

local function applyTint(part, tint)
	local t = tint[part.Name]
	if t then
		part.Color = t.Color or part.Color
		part.Material = t.Material or part.Material
	end
end

local function isDoor(name)
	return name == "GarageDoor" or name == "Door" or string.match(name, "^Door%u") ~= nil or string.match(name, "%uDoor$") ~= nil
end
Scene.isDoor = isDoor

------------------------------------------------------------------------------------------------ build
local LAYERS = { "Geometry", "Glass", "ConditionalGeometry", "Barrier" }

function Scene.build(mission, opts)
	opts = opts or {}
	local scene = { Parts = {}, Props = {}, Missing = {}, Stats = { Placeholders = 0, Modelled = 0, Generated = 0 } }
	local library = {}
	for k, v in pairs(opts.library or {}) do library[k] = v end
	local custom = mission:folder("CustomProps")
	local own = custom and Scene.library({ Name = "Props", Children = custom.Children }) or {} -- a mission's own models win
	for k, v in pairs(own) do library[k] = v end

	local function push(p) if p then scene.Parts[#scene.Parts + 1] = p end end
	for _, layer in ipairs(LAYERS) do
		local folder = mission:folder(layer)
		local function walk(node, condition)
			for _, c in ipairs(node.Children or {}) do
				local cond = c.Attrs and c.Attrs.Condition or condition
				local p = solid(c, cfOf(c), layer)
				if p then
					p.Condition = cond
					if layer == "Barrier" then p.Transparency = 1 end
					push(p)
				end
				walk(c, cond)
			end
		end
		if folder then walk(folder) end
	end

	local function place(node)
		local cf, size = cfOf(node), sizeOf(node)
		if not cf or not size then return end
		scene.Stats.Placeholders += 1
		local attrs = node.Attrs or {}
		local model = (attrs.AltPropModel ~= "" and attrs.AltPropModel) or (node.Name == "LeverageMove" and attrs.Prop) or node.Name
		local layer = isDoor(node.Name) and "Door" or "Prop"
		local tint = tintOf(attrs, opts.colors)
		local generator = G[node.Name]
		local entry = library[model]
		-- generators win over a library stub for scalable props (the stub does not stretch); a Window model in the library wins
		if generator and not (node.Name == "Window" and entry) then
			local out = {}
			generator(out, cf, size, attrs, node.Name)
			for _, p in ipairs(out) do
				p.Layer, p.Source = layer, node.Path
				applyTint(p, tint)
				push(p)
			end
			scene.Stats.Generated += 1
			return
		end
		local double = attrs.DoubleDoor == true
		if not entry and not opts.library then -- no library at all: still say where every prop goes, so a host can clone its own
			scene.Missing[model] = (scene.Missing[model] or 0) + 1
		elseif not entry then
			scene.Missing[model] = (scene.Missing[model] or 0) + 1
			return
		end
		local transforms = double and { mul(cf, at(2.5, 0, 0)), mul(mul(cf, ang(0, math.pi, 0)), at(2.5, 0, 0)) } or { cf }
		scene.Props[#scene.Props + 1] = { Name = node.Name, Model = model, Path = node.Path, Attrs = attrs, Door = layer == "Door", Size = size, CF = cf, Transforms = transforms, Tint = tint, Custom = own[model] ~= nil }
		if entry then
			scene.Stats.Modelled += 1
			for _, t in ipairs(transforms) do
				for _, rel in ipairs(entry.Parts) do
					local p = table.clone(rel)
					p.CF, p.Layer, p.Source = mul(t, rel.CF), layer, node.Path
					applyTint(p, tint)
					push(p)
				end
			end
		end
	end
	local props = mission:folder("Props")
	local function walk(node)
		for _, c in ipairs(node.Children or {}) do
			if c.ClassName == "Part" then place(c) end
			walk(c)
		end
	end
	if props then walk(props) end
	return scene
end

return Scene
