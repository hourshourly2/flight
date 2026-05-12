--Connected - Discord : hours2 - GitHub : hourshourly2 - RobloxUsername : hours2
--[[
	flightController author hours2
]]

local Players = game:GetService("Players")
local UserInputService = game:GetService("UserInputService")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Debris = game:GetService("Debris")

local Maid = require(ReplicatedStorage.Packages.Maid) -- lets this module cleanly reset on respawn instead of stacking old connections
local PlayerStats = require(ReplicatedStorage.PlayerStats) -- keeps flight tuning centralized with your existing player stat system

local localPlayer = Players.LocalPlayer
local flightEvent = ReplicatedStorage.FlightEvent
local flightEffects = ReplicatedStorage.Effects.FlightEffects

local FlightController = {}
FlightController.__index = FlightController

local CONFIG = {
	ToggleKey = Enum.KeyCode.Q, --todo add multiple ways to toggle
	BoostKey = Enum.KeyCode.Space,

	LeftKey = Enum.KeyCode.A,
	RightKey = Enum.KeyCode.D,
	BackKey = Enum.KeyCode.S,

	NormalFOV = 70,
	BoostFOV = 120,
	FOVTweenTime = 0.4,

	LaunchDelay = 0.09, -- gives the jump impulse a tiny moment before physics flight takes over

	DragConstant = 0.7,
	VelocityPower = 1.6, -- nonlinear drag prevents boosted flight from scaling into absurd speeds

	StaminaDrain = 15,
	StaminaRegen = 15,
	BoostResetThreshold = 10, -- stops boost from flickering back on the instant stamina is above 0

	DefaultFlySpeed = PlayerStats.DefaultFlySpeed,
	MaxFlySpeed = PlayerStats.MaxFlySpeed,
	MaxStamina = PlayerStats.MaxStamina,

	StaminaGuiName = "Stamina",
}

-- creates a new controller object and stores all state needed for one local player
function FlightController.new()
	local self = setmetatable({}, FlightController)

	self.maid = Maid.new() -- owns lifetime connections that should last until the controller is destroyed
	self.characterMaid = Maid.new() -- owns character-specific objects because characters get replaced on respawn
	self.flightMaid = Maid.new() -- owns per-flight connections so toggling flight never duplicates Heartbeat

	self.character = nil
	self.humanoid = nil
	self.rootPart = nil
	self.primaryPart = nil
	self.animator = nil

	self.controlModule = nil
	self.staminaFrame = nil

	self.vectorForce = nil
	self.alignOrientation = nil
	self.leftTrail = nil
	self.rightTrail = nil

	self.tracks = {} -- tracks are cached so key presses do not repeatedly LoadAnimation

	self.isFlying = false
	self.isBoosting = false
	self.canBoost = true

	self.isLeftDown = false
	self.isRightDown = false
	self.isBackDown = false

	self.currentForce = CONFIG.DefaultFlySpeed
	self.stamina = CONFIG.MaxStamina

	return self
end

-- starts the controller by grabbing player systems binding input and preparing the current character
function FlightController:init()
	local playerScripts = localPlayer:WaitForChild("PlayerScripts")
	local playerModule = playerScripts:WaitForChild("PlayerModule")

	self.controlModule = require(playerModule:WaitForChild("ControlModule")) -- uses Roblox's movement stack so mobile/controller support stays intact

	local playerGui = localPlayer:WaitForChild("PlayerGui")
	self.staminaFrame = playerGui:WaitForChild(CONFIG.StaminaGuiName):WaitForChild("Background")
	self.staminaFrame.Visible = false -- hidden until flight starts so normal gameplay UI stays clean

	self:bindInput()
	self:bindEffects()

	if localPlayer.Character then
		self:bindCharacter(localPlayer.Character) -- handles cases where the character already loaded before init ran
	end

	self.maid:GiveTask(localPlayer.CharacterAdded:Connect(function(character)
		self:bindCharacter(character) -- rebuilds constraints and animation tracks for the new character body
	end))

	return self
end

-- rebuilds all character-dependent references after spawning or respawning
function FlightController:bindCharacter(character)
	self:stopFlight()
	self.characterMaid:DoCleaning() -- prevents old character physics objects from controlling the new character

	self.character = character
	self.humanoid = character:WaitForChild("Humanoid")
	self.rootPart = character:WaitForChild("HumanoidRootPart")

	character.PrimaryPart = self.rootPart -- force calculations need a stable part to read mass/velocity from
	self.primaryPart = character.PrimaryPart

	self.animator = self.humanoid:WaitForChild("Animator")

	self:setupConstraints()
	self:setupTrails()
	self:loadAnimations()

	self.humanoid:SetAttribute("IsFlying", false) -- other scripts/UI can observe this without requiring this module
	self.humanoid:SetAttribute("Stamina", self.stamina)

	self.characterMaid:GiveTask(self.humanoid.Died:Connect(function()
		self:stopFlight() -- death should always release camera/physics changes immediately
	end))
end

-- clones and attaches the flight constraints to the current character root part
function FlightController:setupConstraints()
	local rootAttachment = self.primaryPart:WaitForChild("RootAttachment")

	self.vectorForce = script.VectorForce:Clone() -- cloned so each respawn gets fresh physics state
	self.alignOrientation = script.AlignOrientation:Clone()

	self.vectorForce.Attachment0 = rootAttachment
	self.alignOrientation.Attachment0 = rootAttachment

	self.vectorForce.Enabled = false
	self.alignOrientation.Enabled = false

	self.vectorForce.Parent = self.primaryPart
	self.alignOrientation.Parent = self.primaryPart

	self.characterMaid:GiveTask(self.vectorForce)
	self.characterMaid:GiveTask(self.alignOrientation)
end

-- creates a trail from a template and wires fresh attachments onto the character
function FlightController:createTrail(templateName, xOffset)
	local trail = script[templateName]:Clone()

	local attachment0 = Instance.new("Attachment")
	attachment0.Name = templateName .. "Start"
	attachment0.Position = Vector3.new(xOffset, 0, 0.65)
	attachment0.Parent = self.primaryPart

	local attachment1 = Instance.new("Attachment")
	attachment1.Name = templateName .. "End"
	attachment1.Position = Vector3.new(xOffset, 0, -0.65)
	attachment1.Parent = self.primaryPart

	trail.Attachment0 = attachment0 -- created at runtime so the template can be dragged in without prewired attachments
	trail.Attachment1 = attachment1
	trail.Enabled = false

	trail.Parent = self.primaryPart

	self.characterMaid:GiveTask(attachment0)
	self.characterMaid:GiveTask(attachment1)
	self.characterMaid:GiveTask(trail)

	return trail
end

-- sets up both boost trails on the current character
function FlightController:setupTrails()
	self.leftTrail = self:createTrail("leftTrail", -1.25)
	self.rightTrail = self:createTrail("rightTrail", 1.25)
end

-- loads all animation tracks once for the current Animator
function FlightController:loadAnimations()
	table.clear(self.tracks) -- old tracks belong to the old Animator so they should not be reused

	self.tracks.Idle = self.animator:LoadAnimation(script.FlyIdle)
	self.tracks.Forward = self.animator:LoadAnimation(script.FlyForward)
	self.tracks.Left = self.animator:LoadAnimation(script.FlyLeft)
	self.tracks.Right = self.animator:LoadAnimation(script.FlyRight)
	self.tracks.Back = self.animator:LoadAnimation(script.FlyBackward)

	for _, track in pairs(self.tracks) do
		self.characterMaid:GiveTask(function()
			track:Stop()
			track:Destroy() -- animationTracks can hold resources after the character is gone
		end)
	end
end

-- connects keyboard input once for the whole controller lifetime
function FlightController:bindInput()
	self.maid:GiveTask(UserInputService.InputBegan:Connect(function(input, gameProcessed)
		if gameProcessed then return end -- avoids hijacking typing/chat/menu input
		self:inputBegan(input)
	end))

	self.maid:GiveTask(UserInputService.InputEnded:Connect(function(input, gameProcessed)
		if gameProcessed then return end -- prevents release logic from firing while the user is typing
		self:inputEnded(input)
	end))
end

-- listens for replicated flight effects from the server
function FlightController:bindEffects()
	self.maid:GiveTask(flightEvent.OnClientEvent:Connect(function(character, effectName)
		if effectName == "Jump" then
			self:playJumpEffect(character) -- server tells clients when shared VFX should appear
		end
	end))
end

-- routes key presses to flight boost and directional animation behavior
function FlightController:inputBegan(input)
	local key = input.KeyCode

	if key == CONFIG.ToggleKey then
		self:toggle()

	elseif key == CONFIG.BoostKey then
		self:startBoost()

	elseif key == CONFIG.LeftKey then
		self.isLeftDown = true
		if self.isFlying then self:playSide("Left") end

	elseif key == CONFIG.RightKey then
		self.isRightDown = true
		if self.isFlying then self:playSide("Right") end

	elseif key == CONFIG.BackKey then
		self.isBackDown = true
		if self.isFlying then self:playBack() end
	end
end

-- routes key releases so held-key animation state stays accurate
function FlightController:inputEnded(input)
	local key = input.KeyCode

	if key == CONFIG.BoostKey then
		self:stopBoost()

	elseif key == CONFIG.LeftKey then
		self.isLeftDown = false
		self:stopTrack("Left")

		if self.isRightDown then
			self:playSide("Right") -- keeps animation matching the remaining held key
		end

	elseif key == CONFIG.RightKey then
		self.isRightDown = false
		self:stopTrack("Right")

		if self.isLeftDown then self:playSide("Left") end

	elseif key == CONFIG.BackKey then
		self.isBackDown = false
		self:stopTrack("Back")
	end
end

-- toggles flight on or off depending on current state
function FlightController:toggle()
	if self.isFlying then
		self:stopFlight()
	else
		self:startFlight()
	end
end

-- enables custom physics flight and starts the frame update loop
function FlightController:startFlight()
	if self.isFlying then return end -- prevents duplicate Heartbeat loops from rapid key presses

	self.humanoid:SetAttribute("IsFlying", true)

	if self.humanoid.FloorMaterial ~= Enum.Material.Air then
		self.humanoid:ChangeState(Enum.HumanoidStateType.Jumping)
		flightEvent:FireServer("Jump") -- server owns the shared effect timing

		task.wait(CONFIG.LaunchDelay)
	end

	self.isFlying = true

	self.vectorForce.Enabled = true
	self.alignOrientation.Enabled = true

	self:stopAllTracks()
	self:playTrack("Idle")

	self.humanoid:ChangeState(Enum.HumanoidStateType.Physics) -- roblox's default controller would fight the custom flight force
	self.staminaFrame.Visible = true

	self.flightMaid:GiveTask(RunService.Heartbeat:Connect(function(dt)
		self:update(dt) -- heartbeat matches physics better than RenderStepped for force updates
	end))
end

-- disables custom physics flight and cleans flight-only state
function FlightController:stopFlight()
	self.isFlying = false
	self.isBoosting = false

	self.flightMaid:DoCleaning() -- makes toggling flight cheap and leak-free

	if self.humanoid then
		self.humanoid:SetAttribute("IsFlying", false) --todo get rid of attribute system

		if self.humanoid.Health > 0 then
			self.humanoid:ChangeState(Enum.HumanoidStateType.Freefall)
		end
	end

	if self.vectorForce then self.vectorForce.Enabled = false end
	if self.alignOrientation then self.alignOrientation.Enabled = false end

	self:stopBoost()
	self:stopAllTracks()

	if self.staminaFrame then
		self.staminaFrame.Visible = false
	end
end

-- starts boost movement if the player is flying moving and has enough stamina
function FlightController:startBoost()
	if not self.isFlying then return end
	if not self.canBoost then return end
	if self.stamina <= 0 then return end

	if self.humanoid.MoveDirection == Vector3.zero then
		self:stopBoost() -- boost without movement feels like wasting stamina
		return
	end

	self.isBoosting = true
	self.currentForce = CONFIG.MaxFlySpeed

	self.leftTrail.Enabled = true
	self.rightTrail.Enabled = true
	--todo add tweens to this

	flightEvent:FireServer("Boost") -- keeps boost VFX/sound authority server-driven
	self:tweenFOV(CONFIG.BoostFOV)
end

-- ends boost and restores normal flight speed/visuals
function FlightController:stopBoost()
	self.isBoosting = false
	self.currentForce = CONFIG.DefaultFlySpeed

	if self.leftTrail then self.leftTrail.Enabled = false end
	if self.rightTrail then self.rightTrail.Enabled = false end

	self:tweenFOV(CONFIG.NormalFOV)
end

-- runs one flight update step for stamina force and animation state
function FlightController:update(dt)
	self:updateStamina(dt)
	self:applyFlightForce()
	self:updateAnimations()
end

-- drains or regenerates stamina based on boost state
function FlightController:updateStamina(dt)
	if self.isBoosting and self.canBoost then
		self.stamina -= CONFIG.StaminaDrain * dt
	else
		self.stamina += CONFIG.StaminaRegen * dt
	end

	self.stamina = math.clamp(self.stamina, 0, CONFIG.MaxStamina)
	self.humanoid:SetAttribute("Stamina", self.stamina) -- attributes let UI react without tight coupling to this module

	if self.stamina <= 0 then
		self.canBoost = false
		self:stopBoost()
	end

	if not self.canBoost and self.stamina > CONFIG.BoostResetThreshold then
		self.canBoost = true -- waiting past a threshold makes boost recovery feel intentional
	end
end

-- applies camera-relative flight force and drag to the character
function FlightController:applyFlightForce()
	local camera = workspace.CurrentCamera
	local mass = self.primaryPart.AssemblyMass

	self.alignOrientation.CFrame = camera.CFrame -- flight should follow where the player is looking
	self.vectorForce.Force = Vector3.new(0, workspace.Gravity, 0) * mass -- cancels gravity before adding movement force

	local moveVector = self.controlModule:GetMoveVector()

	local direction =
		camera.CFrame.RightVector * moveVector.X +
		camera.CFrame.LookVector * -moveVector.Z

	if direction.Magnitude > 0 then
		direction = direction.Unit -- normalizing prevents diagonal input from being faster
	end

	self.vectorForce.Force += direction * self.currentForce * mass

	local velocity = self.primaryPart.AssemblyLinearVelocity

	if velocity.Magnitude > 0 then
		local dragDirection = -velocity.Unit
		local dragPower = velocity.Magnitude ^ CONFIG.VelocityPower

		self.vectorForce.Force += dragDirection * CONFIG.DragConstant * mass * dragPower -- drag gives the flight a controllable top speed
	end
end

-- chooses the correct flight animation based on movement and held keys
function FlightController:updateAnimations()
	if self.humanoid.MoveDirection == Vector3.zero then
		--todo OPTIMIZE LOOOL
		--add stopAllTracks() or smth
		self:stopTrack("Forward")
		self:stopTrack("Left")
		self:stopTrack("Right")
		self:stopTrack("Back")
		self:playTrack("Idle")

		return
	end

	if self.isLeftDown or self.isRightDown or self.isBackDown then
		return -- directional animations get priority over generic forward movement
	end

	self:stopTrack("Idle")
	self:playTrack("Forward")
end

-- plays the left or right flight animation and suppresses conflicting tracks
function FlightController:playSide(sideName)
	self:stopTrack("Idle")
	self:stopTrack("Forward")
	self:stopTrack("Left")
	self:stopTrack("Right")

	if self.isBackDown then
		self:stopTrack("Back") -- side input should visually override backward input
	end

	self:playTrack(sideName)
end

-- plays the backward flight animation
function FlightController:playBack()
	self:stopTrack("Idle")
	self:stopTrack("Forward")
	self:playTrack("Back")
end

-- starts an animation track if it is not already playing
function FlightController:playTrack(trackName)
	local track = self.tracks[trackName]

	if not track.IsPlaying then
		track:Play()
	end
end

-- stops a specific animation track if it is active
function FlightController:stopTrack(trackName)
	local track = self.tracks[trackName]

	if track and track.IsPlaying then
		track:Stop()
	end
end

-- stops every cached flight animation track
function FlightController:stopAllTracks()
	for _, track in pairs(self.tracks) do
		track:Stop()
	end
end

-- smoothly changes camera FOV for boost feedback
function FlightController:tweenFOV(targetFOV)
	local tweenInfo = TweenInfo.new(
		CONFIG.FOVTweenTime,
		Enum.EasingStyle.Back,
		Enum.EasingDirection.Out
	)

	local tween = TweenService:Create(workspace.CurrentCamera, tweenInfo, {
		FieldOfView = targetFOV,
	})

	tween:Play()
end

-- plays the shared jump effect at the given character's root position
function FlightController:playJumpEffect(character)
	local rootPart = character:WaitForChild("HumanoidRootPart")
	local jumpEffect = flightEffects.Jump:Clone()

	jumpEffect.Parent = workspace.Effects
	jumpEffect.Position = rootPart.Position - Vector3.new(0, 3.75, 0)

	local tweenInfo = TweenInfo.new(0.4, Enum.EasingStyle.Quart, Enum.EasingDirection.Out)

	local tween = TweenService:Create(jumpEffect, tweenInfo, {
		Size = jumpEffect.Size + Vector3.new(25, 0, 25),
		Transparency = 1,
	})

	tween:Play()
	Debris:AddItem(jumpEffect, 0.4) -- keeps short-lived VFX from piling up during repeated jumps
end

-- fully shuts down the controller and releases all managed resources
function FlightController:destroy()
	self:stopFlight()

	self.flightMaid:DoCleaning()
	self.characterMaid:DoCleaning()
	self.maid:DoCleaning()

	table.clear(self.tracks)
end

return FlightController
