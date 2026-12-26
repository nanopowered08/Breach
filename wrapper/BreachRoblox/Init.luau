--!nonstrict
--[==[
	BreachRoblox — the Roblox adapter entry point (adapter v0.1). Loaded through BreachLoader like everything else, so its relative requires work.

	    local Adapter = Breach.require("wrapper/BreachRoblox/Init")
	    local run = Adapter.start(Breach, {
	        MissionValue = game.ServerStorage.MissionCode,   -- a ModuleScript made by wrapper/ImportMission.command.luau, or a StringValue
	                                                     -- or MissionCode = "<the code>", or MissionUrl = "<somewhere that serves it>"
	        RenderMap = true,         -- build the geometry as Parts (default true)
	        RenderProps = true,       -- place props and doors from the prop library (default true; needs ReplicatedStorage.Assets.Props, see below)
	        ApplyLighting = true,     -- apply the mission's LightingSettings preset from ReplicatedStorage.Assets.LightingSettings (default true)
	        PropsLibrary = nil,       -- a Folder of prop Models; default ReplicatedStorage.Assets.Props
	        ShowBarriers = false, ShowNodes = false, LogEvents = false,
	        Seed = nil, TwoPhase = false, Difficulty = 3, BotYOffset = 2.5, PlayerYOffset = 0,
	        -- the seed: Workspace attribute "BreachSeed" first, then Seed, else a fresh random one each run (printed, and kept in the attribute "BreachSeedInUse")
	    })
	    run.Stop()

	Prop library: a mission only has placeholders for its props and doors. Insert Templates/Props.rbxm of the missions repo into Studio (drag the file in)
	and move its `Assets` folder under ReplicatedStorage (the same setup the Prop Preview plugin asks for). Without it the map has no doors or props.

	Returns nil, reason when the mission cannot be loaded (the reason is also printed). Mission codes are not part of this repo.
]==]

local RunService = game:GetService("RunService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local HttpService = game:GetService("HttpService")

local M = {
	Codec = require("../../breach-codec/BreachCodec"),
	Zstd = require("../../breach-codec/BreachZstd"),
	Mission = require("../../breach-codec/BreachMission"),
	Validator = require("../../breach-codec/BreachValidator"),
	World = require("../../breach-codec/BreachWorld"),
	Setup = require("../../breach-codec/BreachSetup"),
	Session = require("../../breach-codec/BreachSession"),
	Logic = require("../../breach-codec/BreachLogic"),
	Nav = require("../../breach-codec/BreachNav"),
	Bots = require("../../breach-codec/BreachBots"),
	Props = require("../../breach-codec/BreachProps"),
	Sight = require("../../breach-codec/BreachSight"),
	Scene = require("../../breach-codec/BreachScene"),
	Encode = require("../../breach-codec/BreachEncode"),
	ZstdCompress = require("../../breach-codec/BreachZstdCompress"),
	Hacking = require("../../breach-codec/BreachHacking"),
	Shuffle = require("../../breach-codec/BreachShuffle"),
	Trespass = require("../../breach-codec/BreachTrespass"),
	Alert = require("../../breach-codec/BreachAlert"),
	CombatData = require("../../breach-codec/BreachCombatData"),
	Combat = require("../../breach-codec/BreachCombat"),
	Explosives = require("../../breach-codec/BreachExplosives"),
	Spawner = require("../../breach-codec/BreachSpawner"),
	Expr = require("../../breach-codec/BreachExpr"),
	Hostage = require("../../breach-codec/BreachHostage"),
	Behavior = require("../../breach-codec/BreachBehavior"),
}
local Core = require("./Core")
local RobloxHost = require("./RobloxHost")

local Adapter = { VERSION = "0.1.0", Modules = M }

local function fetchCode(options)
	local code
	if type(options.MissionCode) == "string" then
		code = options.MissionCode
	end
	if code == nil and options.MissionValue then
		local v = options.MissionValue
		if v:IsA("StringValue") then
			code = v.Value
		elseif v:IsA("ModuleScript") then
			code = require(v)
		end
	end
	if (code == nil or code == "") and options.MissionUrl then
		code = HttpService:GetAsync(options.MissionUrl, true)
	end
	if type(code) ~= "string" then
		return nil, "no mission code found. Run wrapper/ImportMission.command.luau in the Command Bar to create ServerStorage.MissionCode (or set MissionCode, MissionValue or MissionUrl)"
	end
	return (code:gsub("^%s+", ""):gsub("%s+$", ""))
end

function Adapter.start(Breach, options)
	options = options or {}
	local okFetch, code, why = pcall(fetchCode, options)
	if not okFetch then
		code, why = nil, code
	end
	if not code then
		warn("[Breach] " .. tostring(why))
		return nil, why
	end
	local t0 = os.clock()
	-- The seed decides everything the mission randomises (variables, shuffles, patrol picks): the Workspace attribute "BreachSeed", else options.Seed,
	-- else a fresh random one. The one in use is printed and kept in the Workspace attribute "BreachSeedInUse", so a run can be replayed.
	local seed, seedSource, ignoredSeed = Core.resolveSeed(workspace:GetAttribute("BreachSeed"), options.Seed, function()
		return Random.new():NextInteger(1, 2147483646)
	end)
	if ignoredSeed ~= nil then
		warn(("[Breach] the BreachSeed attribute %q is not a whole number from 0 to 4294967295; ignored"):format(tostring(ignoredSeed)))
	end
	print(("[Breach] seed %d (%s)"):format(seed, seedSource))
	workspace:SetAttribute("BreachSeedInUse", seed)
	local session, info = Core.loadMission(M, code, { seed = seed, difficulty = options.Difficulty, twoPhase = options.TwoPhase == true, applyLayout = options.ApplyLayout ~= false,
		yield = options.AsyncLoad ~= false and Core.frameBudget(task.wait, os.clock, options.LoadBudget or 0.008) or nil })
	if not session then
		warn("[Breach] could not load the mission: " .. tostring(info))
		return nil, info
	end
	local host = RobloxHost.new(options)

	-- M11.0: what the mission declares about shuffling its layout (PartCollection / ShuffleTarget, folder-level options). Information only: nothing is moved yet.
	if options.ShuffleSurvey ~= false then
		local okS, lines = pcall(function() return M.Shuffle.report(M.Shuffle.survey(info.Mission), 90) end)
		if okS then
			for _, line in ipairs(lines) do print("[Breach] shuffle: " .. line) end
		else
			print("[Breach] shuffle survey failed: " .. tostring(lines))
		end
	end
	do
		-- M11.1a/b: which target each PartCollection went to for this seed, and what moved with it. The layout was applied before the world was built
		-- (ApplyLayout = false keeps the staging layout and only prints what the layout would be).
		local layout = info.Layout
		if layout == nil and M.Shuffle.layout and options.ShuffleSurvey ~= false then
			local okD, l = pcall(M.Shuffle.layout, info.Mission, seed)
			layout = okD and l or nil
		end
		if layout then
			local okL, layoutLines = pcall(M.Shuffle.layoutReport, layout, 30)
			if okL then
				for _, line in ipairs(layoutLines) do print("[Breach] " .. line) end
			else
				print("[Breach] layout failed: " .. tostring(layoutLines))
			end
		end
		if info.LayoutStats then
			print(("[Breach] layout applied: %d nodes moved with %d collections, %d nav points"):format(info.LayoutStats.Nodes, info.LayoutStats.Collections, info.LayoutStats.NavPoints))
		elseif info.LayoutError then
			warn("[Breach] layout not applied, the mission runs unshuffled: " .. tostring(info.LayoutError))
		end
	end

	-- The mission's lighting preset (MissionSetup.LightingSettings), taken from the prop library's presets. Set ApplyLighting = false to keep the place's own.
	local setting = info.Setup and info.Setup.LightingSettings
	if options.ApplyLighting ~= false and setting ~= nil then
		local assets = ReplicatedStorage:FindFirstChild("Assets")
		local okL, applied, whyL = pcall(host.applyLighting, host, setting, assets and assets:FindFirstChild("LightingSettings"))
		if okL and applied then
			print(("[Breach] lighting preset %s applied"):format(applied))
		else
			print("[Breach] lighting not applied: " .. tostring(okL and whyL or applied))
		end
	end
	local adapter = Core.new(session, host, { maxDt = options.MaxDt })
    host.Combat = session.Combat
	print(("[Breach] mission %s ready in %.1fs: %d bots (engine %s)"):format(tostring(info.MapId), os.clock() - t0, #session.Bots:alive(), Breach and Breach.version and Breach.version() or "?"))

	if options.RenderMap ~= false then
		task.spawn(function()
			local library
			if options.RenderProps ~= false then
				library = options.PropsLibrary
				if not library then
					local assets = ReplicatedStorage:FindFirstChild("Assets")
					library = assets and assets:FindFirstChild("Props")
				end
				if not library then
					print("[Breach] no prop library: only generated props are drawn. Insert Props.rbxm and move its Assets folder under ReplicatedStorage (see wrapper/BreachRoblox/Init.luau)")
				end
			end
			-- the engine decides what the map looks like (BreachScene); the host only draws it
			local ok, err = pcall(function()
				local scene = M.Scene.build(info.Mission, { colors = info.Setup and info.Setup.Colors })
				if options.ShowNodes then host:renderNodes(info.Mission) end
				print(("[Breach] map rendered: %d parts"):format(host:renderScene(scene, options)))
				if library then
					local placed, missing = host:renderModels(scene, library)
					print(("[Breach] props placed: %d models"):format(placed))
					local kinds = {}
					for name, count in pairs(missing) do kinds[#kinds + 1] = name .. "=" .. count end
					table.sort(kinds)
					if #kinds > 0 then print("[Breach] not drawn: " .. table.concat(kinds, ", ")) end
				end
			end)
			if not ok then print("[Breach] map render failed: " .. tostring(err)) end
		end)
	end

	-- M12: options.ExportCode = true writes the mission code to ReplicatedStorage.BreachExport (one StringValue per piece).
	if options.ExportCode then
		task.spawn(function()
			local pieces, why = Core.exportCode(M, info.Decoded)
			if not pieces then
				print("[Breach] export failed: " .. tostring(why))
				return
			end
			local old = ReplicatedStorage:FindFirstChild("BreachExport")
			if old then old:Destroy() end
			local folder = Instance.new("Folder")
			folder.Name = "BreachExport"
			for i, piece in ipairs(pieces) do
				local value = Instance.new("StringValue")
				value.Name, value.Value, value.Parent = "Piece" .. i, piece, folder
			end
			folder.Parent = ReplicatedStorage
			print(("[Breach] exported %d piece(s) to ReplicatedStorage.BreachExport"):format(#pieces))
		end)
	end

	local failures = 0
	local conn
	conn = RunService.Heartbeat:Connect(function(dt)
		local ok, err = pcall(function()
			adapter:syncPlayers(host:getPlayers())
            local combat = session.Combat
			if combat then
				for _, plr in ipairs(game:GetService("Players"):GetPlayers()) do
					local char = plr.Character
					if char then
						local id = tostring(plr.UserId)
						if char:GetAttribute("BreachLieDown") == true then
							if not combat:posing(id) then
								combat:lieDown(id)
							end
						elseif combat:posing(id) then
							combat:standUp(id)
						end
					end
				end
			end
			adapter:step(dt)
		end)
		if ok then
			failures = 0
		else
			failures += 1
			if failures == 1 then warn("[Breach] frame error: " .. tostring(err)) end
			if failures >= 30 then
				warn("[Breach] too many frame errors in a row; stopping")
				conn:Disconnect()
			end
		end
	end)

	return {
		Adapter = adapter, Session = session, Host = host, Info = info,
		Stop = function() conn:Disconnect(); host:destroy() end,
	}
end

return Adapter
