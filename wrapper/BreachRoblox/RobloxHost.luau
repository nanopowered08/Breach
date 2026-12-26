--!nonstrict
--[==[
	BreachRoblox.RobloxHost — the Instance-based host for BreachRoblox.Core (adapter v0.1). Roblox only: it cannot run under the plain Luau CLI.

	Shows the mission as Parts under Workspace.BreachWorld:
	    Map/      the exported geometry (Geometry and Barrier folders), built in chunks so the server does not freeze
	    Bots/     one simple rig per engine bot (body, head, name + state label); moved every frame from the engine position
	    Debug/    optional: the patrol nodes
	Reads players from the Players service. A character can set the attribute "BreachStance" to "stand", "crouch" or "sprint", and "BreachArmed" (true/false; default: holding a Tool) and "BreachWeapon" ("holstered", "drawn" or "concealed"). Guards flee only from an armed player.
	Sets Workspace attribute "BreachAlertLevel" (0..3) when the alert level changes.
]==]

local Core = require("./Core")
local Players = game:GetService("Players")
local Debris = game:GetService("Debris")

local Host = {}
Host.__index = Host

local CLASS_COLORS = {
	Sec = Color3.fromRGB(70, 90, 140),
	Civ = Color3.fromRGB(150, 150, 150),
}
local DEFAULT_COLOR = Color3.fromRGB(120, 120, 120)

function Host.new(options)
	options = options or {}
	local old = workspace:FindFirstChild("BreachWorld")
	if old then old:Destroy() end
	local root = Instance.new("Folder")
	root.Name = "BreachWorld"
	local map = Instance.new("Folder")
	map.Name = "Map"
	map.Parent = root
	local bots = Instance.new("Folder")
	bots.Name = "Bots"
	bots.Parent = root
	root.Parent = workspace
	return setmetatable({
		Root = root, MapFolder = map, BotsFolder = bots, Rigs = {}, Options = options,
		BotYOffset = options.BotYOffset or 2.5, PlayerYOffset = options.PlayerYOffset or 0,
	}, Host)
end

function Host:destroy()
    self.Explosives = nil
	self.Root:Destroy()
	self.Rigs = {}
end

---------------------------------------------------------------------------------------------------------- bots
local function labelText(info, state)
	return ("%s\n%s"):format(tostring(info.Name), tostring(state or ""))
end

function Host:createBot(info)
	local model = Instance.new("Model")
	model.Name = "Bot_" .. tostring(info.Id)

	local body = Instance.new("Part")
	body.Name = "Body"
	body.Size = Vector3.new(2, 3, 1)
	body.Anchored = true
	body.CanCollide = false
	body.Material = Enum.Material.SmoothPlastic
	body.Color = CLASS_COLORS[info.Class] or DEFAULT_COLOR
	body.Parent = model

	local head = Instance.new("Part")
	head.Name = "Head"
	head.Shape = Enum.PartType.Ball
	head.Size = Vector3.new(1.2, 1.2, 1.2)
	head.Anchored = true
	head.CanCollide = false
	head.Material = Enum.Material.SmoothPlastic
	head.Color = Color3.fromRGB(235, 200, 170)
	head.CFrame = body.CFrame * CFrame.new(0, 2.1, 0)
	head.Parent = model

	local gui = Instance.new("BillboardGui")
	gui.Size = UDim2.fromOffset(180, 44)
	gui.StudsOffset = Vector3.new(0, 2.2, 0)
	gui.AlwaysOnTop = true
	gui.Adornee = head
	local label = Instance.new("TextLabel")
	label.Size = UDim2.fromScale(1, 1)
	label.BackgroundTransparency = 1
	label.TextColor3 = Color3.new(1, 1, 1)
	label.TextStrokeTransparency = 0.4
	label.TextScaled = true
	label.Font = Enum.Font.GothamMedium
	label.Text = labelText(info, info.State)
	label.Parent = gui
	gui.Parent = head

	model.PrimaryPart = body
	model:SetAttribute("BotId", info.Id)
	model:SetAttribute("BotClass", info.Class)
	model:SetAttribute("BotWeapon", info.Weapon)
	model.Parent = self.BotsFolder
	self.Rigs[info.Id] = { Model = model, Label = label, Info = info, State = info.State }
end

function Host:updateBot(id, x, y, z, fx, fz, state)
	local rig = self.Rigs[id]
	if not rig then return end
	local pos = Vector3.new(x, y + self.BotYOffset, z)
	local look = Vector3.new(fx or 0, 0, fz or 1)
	if look.Magnitude < 1e-4 then look = Vector3.new(0, 0, 1) end
	rig.Model:PivotTo(CFrame.lookAt(pos, pos + look))
	if state ~= rig.State then
		rig.State = state
		rig.Label.Text = labelText(rig.Info, state)
		rig.Model:SetAttribute("BotState", state)
	end
end

function Host:removeBot(id)
	local rig = self.Rigs[id]
	if rig then
		rig.Model:Destroy()
		self.Rigs[id] = nil
	end
end

---------------------------------------------------------------------------------------------------------- alert and events
function Host:alertChanged(level, before)
	workspace:SetAttribute("BreachAlertLevel", level)
	if before ~= nil then
		print(("[Breach] alert level %s -> %s"):format(tostring(before), tostring(level)))
	end
end

-- M9d: a guard's round hit the player. The engine's damage (the S97: 0.5 per round, on PlayerMaxHealth 100) is scaled to the Humanoid's MaxHealth.
function Host:damagePlayer(playerId, amount)
	local plr = Players:GetPlayerByUserId(tonumber(playerId) or -1)
	local hum = plr and plr.Character and plr.Character:FindFirstChildOfClass("Humanoid")
	if hum and hum.Health > 0 then
		hum:TakeDamage(amount * hum.MaxHealth / (self.Options.PlayerMaxHealth or 100))
	end
end

-- M9d: a short neon line from the guard to the player for every round fired; a miss lands a little to the side. At most 40 at a time.
function Host:tracer(botId, playerId, hit)
	local rig = self.Rigs[botId]
	local plr = Players:GetPlayerByUserId(tonumber(playerId) or -1)
	local hrp = plr and plr.Character and plr.Character:FindFirstChild("HumanoidRootPart")
	if not (rig and rig.Model.PrimaryPart and hrp) or (self.TracerCount or 0) >= 40 then return end
	self.TracerCount = (self.TracerCount or 0) + 1
	self.TracerSeq = (self.TracerSeq or 0) + 1
	local from = rig.Model.PrimaryPart.Position + Vector3.new(0, 1.5, 0)
	local to = hrp.Position
	if not hit then
		local side = (self.TracerSeq % 2 == 0) and 1 or -1
		to += Vector3.new(side * (1.5 + (self.TracerSeq % 3)), (self.TracerSeq % 2) - 0.5, side * 1.5)
	end
	local dist = (to - from).Magnitude
	if dist < 0.1 then
		self.TracerCount -= 1
		return
	end
	local part = Instance.new("Part")
	part.Name = "Tracer"
	part.Anchored, part.CanCollide, part.CanQuery, part.CanTouch = true, false, false, false
	part.Material = Enum.Material.Neon
	part.Color = hit and Color3.fromRGB(255, 120, 60) or Color3.fromRGB(255, 220, 120)
	part.Size = Vector3.new(0.08, 0.08, dist)
	part.CFrame = CFrame.lookAt(from:Lerp(to, 0.5), to)
	part.Parent = self.BotsFolder
	Debris:AddItem(part, 0.07)
	task.delay(0.08, function() self.TracerCount = math.max(0, (self.TracerCount or 1) - 1) end)
end

function Host:event(ev)
	if ev.Source == "Combat" then
		if ev.Kind == "PlayerHit" then
			self:damagePlayer(ev.Player, ev.Damage)
			if ev.Health > 0 then
				local plr = Players:GetPlayerByUserId(tonumber(ev.Player) or -1)
				if plr and plr.Character then
					plr.Character:SetAttribute("BreachDown", nil)
				end
			end
		elseif ev.Kind == "GuardFired" then
			self:tracer(ev.Bot, ev.Player, ev.Hit)
		elseif ev.Kind == "PhaseChanged" then
			self:combatPhaseChanged(ev.Phase, ev.Prev, ev.Why)
		elseif ev.Kind == "BotHit" then
			self:updateBotHealth(ev.Bot)
		elseif ev.Kind == "BotDied" then
			local rig = self.Rigs[ev.Bot]
			if rig then
				for _, p in ipairs(rig.Model:GetDescendants()) do
					if p:IsA("BasePart") then
						p.Color = Color3.fromRGB(45, 45, 45)
					end
				end
			end
		elseif ev.Kind == "GuardKnows" then
			local rig = self.Rigs[ev.Bot]
			if rig then
				rig.Model:SetAttribute("BotKnows", ev.Player)
			end
		elseif ev.Kind == "GuardLostTrack" then
			local rig = self.Rigs[ev.Bot]
			if rig then
				rig.Model:SetAttribute("BotKnows", nil)
			end
		elseif ev.Kind == "GuardReloading" then
			local rig = self.Rigs[ev.Bot]
			if rig then
				rig.Model:SetAttribute("BotReloading", true)
			end
		elseif ev.Kind == "PlayerDown" then
			local plr = Players:GetPlayerByUserId(tonumber(ev.Player) or -1)
			if plr and plr.Character then
				plr.Character:SetAttribute("BreachDown", true)
			end
		elseif ev.Kind == "PoseStarted" then
			-- keep the character attribute in step with the engine's stance, or syncPlayers would overwrite it back to "stand"
			local plr = Players:GetPlayerByUserId(tonumber(ev.Player) or -1)
			if plr and plr.Character then
				plr.Character:SetAttribute("BreachStance", "lying")
			end
		elseif ev.Kind == "PoseEnded" then
			local plr = Players:GetPlayerByUserId(tonumber(ev.Player) or -1)
			if plr and plr.Character then
				plr.Character:SetAttribute("BreachStance", "stand")
			end
		end
	elseif ev.Source == "Explosives" then
		if ev.Kind == "GrenadeThrown" then
			self:spawnExplosive(ev.Id, "Grenade", ev.X, ev.Y, ev.Z)
		elseif ev.Kind == "C4Planted" then
			self:spawnExplosive(ev.Id, "C4", ev.X, ev.Y, ev.Z)
		elseif ev.Kind == "C4Armed" then
			self:armExplosive(ev.Id)
		elseif ev.Kind == "Explosion" then
			self:explode(ev.X, ev.Y, ev.Z, ev.Radius)
			self:removeExplosive(ev.Id)
		elseif ev.Kind == "C4Disarmed" then
			self:removeExplosive(ev.Id)
		end
	end
	if self.Options.LogEvents then
		print(("[Breach] %s.%s %s"):format(tostring(ev.Source), tostring(ev.Kind), tostring(ev.Bot or ev.Spawner or ev.Level or "")))
	end
end

---------------------------------------------------------------------------------------------------------- players
function Host:getPlayers()
	local out = {}
	for _, plr in ipairs(Players:GetPlayers()) do
		local char = plr.Character
		local hrp = char and char:FindFirstChild("HumanoidRootPart")
		if hrp then
			local p = hrp.Position
			-- armed: the attribute "BreachArmed" (true/false) wins; without it a character holding a Tool counts as armed [P]
			local armed = char:GetAttribute("BreachArmed")
			if armed == nil then armed = char:FindFirstChildOfClass("Tool") ~= nil end
			-- weapon state (M9a): the attribute "BreachWeapon" = "holstered" | "drawn" | "concealed"; without it, armed means "drawn"
			local weapon = char:GetAttribute("BreachWeapon")
			if weapon ~= "holstered" and weapon ~= "drawn" and weapon ~= "concealed" then weapon = armed and "drawn" or "holstered" end
			local hum = char:FindFirstChildOfClass("Humanoid")
			local fraction = hum and hum.MaxHealth > 0 and math.clamp(hum.Health / hum.MaxHealth, 0, 1) or nil -- the engine mirrors the real health (healing, respawns)
			out[#out + 1] = { Id = tostring(plr.UserId), HealthFraction = fraction, X = p.X, Y = p.Y + self.PlayerYOffset, Z = p.Z, Stance = char:GetAttribute("BreachStance") or "stand", Armed = weapon == "drawn", Weapon = weapon }
		end
	end
	return out
end

---------------------------------------------------------------------------------------------------------- the map
local function cframeOf(props)
	local cf = props.CFrame
	if not cf or not cf.Position then return nil end
	local p, e = cf.Position, cf.EulerXYZ or { X = 0, Y = 0, Z = 0 }
	return CFrame.new(p.X, p.Y, p.Z) * CFrame.fromEulerAnglesXYZ(e.X, e.Y, e.Z)
end

local function material(part, name)
	local ok, m = pcall(function() return Enum.Material[name] end)
	if ok and m then part.Material = m end
end

local CLASSES = { Wedge = "WedgePart", CornerWedge = "CornerWedgePart" }

-- Draws BreachScene's parts, grouped by layer. ConditionalGeometry is left out (nothing evaluates its conditions yet) unless
-- options.ShowConditional. Yields every 250 parts. Returns how many parts were made.
function Host:renderScene(scene, options)
	options = options or {}
	local breathe = Core.frameBudget(task.wait, os.clock, options.LoadBudget or 0.008)
	local groups, count = {}, 0
	for _, p in ipairs(scene.Parts) do
		if p.Layer ~= "ConditionalGeometry" or options.ShowConditional then
			local group = groups[p.Layer]
			if not group then
				group = Instance.new("Folder")
				group.Name = p.Layer
				group.Parent = self.MapFolder
				groups[p.Layer] = group
			end
			local part = Instance.new(CLASSES[p.Shape] or "Part")
			part.Name = p.Name or "Part"
			part.Anchored = true
			if p.Shape == "Ball" or p.Shape == "Cylinder" then part.Shape = Enum.PartType[p.Shape] end
			part.Size = Vector3.new(math.max(p.Size[1], 0.05), math.max(p.Size[2], 0.05), math.max(p.Size[3], 0.05))
			part.CFrame = CFrame.new(table.unpack(p.CF))
			part.Color = Color3.new(p.Color[1], p.Color[2], p.Color[3])
			material(part, p.Material)
			part.Transparency = p.Transparency
			part.CanCollide = p.Collide
			if p.Layer == "Barrier" then
				part.Color = Color3.fromRGB(200, 40, 40)
				part.Transparency = options.ShowBarriers and 0.8 or 1
				part.CanQuery = false
			end
			if p.Mesh then
				local mesh = Instance.new("SpecialMesh")
				mesh.MeshType = Enum.MeshType.FileMesh
				mesh.MeshId, mesh.TextureId = p.Mesh.MeshId, p.Mesh.TextureId
				mesh.Scale = part.Size
				part.Size = Vector3.new(0.05, 0.05, 0.05)
				mesh.Parent = part
			end
			part.Parent = group
			count += 1
			breathe()
		end
	end
	return count
end

-- Clones real models from the prop library onto scene.Props (each transform is where the model's Base goes). Doors are drawn
-- closed. Returns how many models were placed and a name -> count table of placeholders the library has no model for.
function Host:renderModels(scene, library)
	local breathe = Core.frameBudget(task.wait, os.clock, 0.008)
	local group = Instance.new("Folder")
	group.Name = "Props"
	group.Parent = self.MapFolder
	local placed, missing = 0, {}
	for i, prop in ipairs(scene.Props) do
		local template = not prop.Custom and library:FindFirstChild(prop.Model)
		if template then
			for _, t in ipairs(prop.Transforms) do
				local clone = template:Clone()
				local base = clone:FindFirstChild("Base", true)
				local offset = base and base.CFrame:ToObjectSpace(clone:GetPivot()) or CFrame.identity
				clone:PivotTo(CFrame.new(table.unpack(t)) * offset)
				if base and #prop.Transforms > 1 then base:Destroy() end
				for _, d in ipairs(clone:GetDescendants()) do
					if d:IsA("BasePart") then
						d.Anchored = true
						local tint = prop.Tint[d.Name]
						if tint then
							if tint.Color then d.Color = Color3.new(tint.Color[1], tint.Color[2], tint.Color[3]) end
							if tint.Material then material(d, tint.Material) end
						end
					end
				end
				clone.Parent = group
				placed += 1
			end
		elseif not prop.Custom then
			missing[prop.Model] = (missing[prop.Model] or 0) + 1
		end
		breathe()
	end
	return placed, missing
end

-- Debug: the Nodes folder as small green balls (option ShowNodes).
function Host:renderNodes(mission)
	local debug = Instance.new("Folder")
	debug.Name = "Debug"
	debug.Parent = self.Root
	local function mark(node)
		local cf = node.Props and cframeOf(node.Props)
		if cf then
			local dot = Instance.new("Part")
			dot.Shape = Enum.PartType.Ball
			dot.Size = Vector3.new(1, 1, 1)
			dot.Anchored, dot.CanCollide, dot.CanQuery = true, false, false
			dot.Material = Enum.Material.Neon
			dot.Color = Color3.fromRGB(0, 255, 120)
			dot.CFrame, dot.Name, dot.Parent = cf, node.Name, debug
		end
		for _, child in ipairs(node.Children or {}) do mark(child) end
	end
	local nodes = mission:folder("Nodes")
	if nodes then mark(nodes) end
end

-- Applies a mission's `LightingSettings` (MissionSetup) from the prop library's lighting presets: a Folder per preset whose attributes are
-- Lighting properties (Brightness, OutdoorAmbient, EnvironmentDiffuseScale) and whose children are the effects (Sky, Atmosphere, Blur, SunRays,
-- ColorCorrection, Clouds). `setting` is the preset name, or a table that holds it (`Preset` / `Name` / first entry). `presets` is
-- ReplicatedStorage.Assets.LightingSettings. Effects of a class the preset brings replace the ones already in Lighting; Clouds go under
-- Workspace.Terrain (the only place Studio shows them). Returns the preset name, or nil, reason.
function Host:applyLighting(setting, presets)
	local name = setting
	if type(setting) == "table" then
		name = setting.Preset or setting.Name or setting[1]
	end
	if type(name) ~= "string" or name == "" then
		return nil, "the mission's LightingSettings is not a preset name"
	end
	if not presets then
		return nil, "no lighting presets (ReplicatedStorage.Assets.LightingSettings)"
	end
	local folder = presets:FindFirstChild(name)
	if not folder then
		local have = {}
		for _, c in ipairs(presets:GetChildren()) do have[#have + 1] = c.Name end
		return nil, ("no lighting preset named \"%s\" (have: %s)"):format(name, table.concat(have, ", "))
	end
	local Lighting = game:GetService("Lighting")
	local brought = {}
	for _, c in ipairs(folder:GetChildren()) do brought[c.ClassName] = true end
	for _, c in ipairs(Lighting:GetChildren()) do
		if brought[c.ClassName] then c:Destroy() end
	end
	if brought.Clouds then
		for _, c in ipairs(workspace.Terrain:GetChildren()) do
			if c:IsA("Clouds") then c:Destroy() end
		end
	end
	for key, value in pairs(folder:GetAttributes()) do
		pcall(function() Lighting[key] = value end)
	end
	for _, c in ipairs(folder:GetChildren()) do
		local clone = c:Clone()
		clone.Parent = c:IsA("Clouds") and workspace.Terrain or Lighting
	end
	return name
end

---------------------------------------------------------------------------------------------------------- M9: combat
-- The combat phase (BreachCombat): Calm | Searching | Attacking, on the Workspace so client scripts can read it.
function Host:combatPhaseChanged(phase, prev, why)
	workspace:SetAttribute("BreachCombatPhase", phase)
	if prev then
		print(("[Breach] combat phase %s -> %s (%s)"):format(tostring(prev), tostring(phase), tostring(why or "")))
	end
end

-- A guard's health bar, shown only for classes that say so (BreachCombatData: Health above 200 or ForceHealthDisplay).
-- Needs host.Combat = session.Combat (set in Init.luau). Updated from BotHit events.
function Host:updateBotHealth(id)
	local rig = self.Rigs[id]
	if not (rig and self.Combat) then
		return
	end
	local hp, max, shows = self.Combat:botHealth(id)
	if not hp or not shows then
		return
	end
	if not rig.HealthBar then
		local gui = Instance.new("BillboardGui")
		gui.Name = "Health"
		gui.Size = UDim2.fromOffset(120, 8)
		gui.StudsOffset = Vector3.new(0, 3.4, 0)
		gui.AlwaysOnTop = true
		local back = Instance.new("Frame")
		back.Size = UDim2.fromScale(1, 1)
		back.BackgroundColor3 = Color3.fromRGB(25, 25, 25)
		back.BorderSizePixel = 0
		back.Parent = gui
		local bar = Instance.new("Frame")
		bar.Name = "Bar"
		bar.Size = UDim2.fromScale(1, 1)
		bar.BackgroundColor3 = Color3.fromRGB(220, 60, 60)
		bar.BorderSizePixel = 0
		bar.Parent = back
		gui.Parent = rig.Model.PrimaryPart
		rig.HealthBar = bar
	end
	rig.HealthBar.Size = UDim2.fromScale(math.clamp(hp / math.max(max, 1), 0, 1), 1)
end

-- M9e: a thrown grenade or a planted C4 as a small neon ball, removed when it goes off (or is disarmed).
function Host:spawnExplosive(id, kind, x, y, z)
	self.Explosives = self.Explosives or {}
	if self.Explosives[id] then
		return
	end
	local part = Instance.new("Part")
	part.Name = kind .. "_" .. tostring(id)
	part.Shape = Enum.PartType.Ball
	part.Size = Vector3.new(0.6, 0.6, 0.6)
	part.Anchored, part.CanCollide, part.CanQuery, part.CanTouch = true, false, false, false
	part.Material = Enum.Material.Neon
	part.Color = kind == "Grenade" and Color3.fromRGB(70, 130, 70) or Color3.fromRGB(170, 70, 40)
	part.CFrame = CFrame.new(x, y + 0.3, z)
	part.Parent = self.Root
	self.Explosives[id] = part
end

function Host:armExplosive(id)
	local part = self.Explosives and self.Explosives[id]
	if part then
		part.Color = Color3.fromRGB(255, 90, 40)
	end
end

function Host:removeExplosive(id)
	local part = self.Explosives and self.Explosives[id]
	if part then
		part:Destroy()
		self.Explosives[id] = nil
	end
end

-- The blast: a neon sphere that grows to the radius and fades.
function Host:explode(x, y, z, radius)
	radius = math.max(radius or 5, 1)
	local part = Instance.new("Part")
	part.Name = "Explosion"
	part.Shape = Enum.PartType.Ball
	part.Size = Vector3.new(1, 1, 1)
	part.Anchored, part.CanCollide, part.CanQuery, part.CanTouch = true, false, false, false
	part.Material = Enum.Material.Neon
	part.Color = Color3.fromRGB(255, 170, 60)
	part.Transparency = 0.2
	part.CFrame = CFrame.new(x, y, z)
	part.Parent = self.Root
	local tween = game:GetService("TweenService"):Create(part, TweenInfo.new(0.35, Enum.EasingStyle.Quart, Enum.EasingDirection.Out), {
		Size = Vector3.new(radius * 2, radius * 2, radius * 2),
		Transparency = 1,
	})
	tween:Play()
	Debris:AddItem(part, 0.4)
end

return Host
