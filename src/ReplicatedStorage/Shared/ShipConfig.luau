--!strict
-- ShipConfig: Tuned Vanguard MK-II flight, orbital Hill-sphere, landing gear,
-- atmospheric re-entry, boarding, and camera configuration.

local ShipConfig = {
	ShipName = "Vanguard MK-II",

	-- Speed envelope (relative to active orbital reference frame)
	AtmoMaxSpeed = 240,
	SpaceMaxSpeed = 680,
	PulseSpeed = 3200,
	ReverseMaxSpeed = 95,
	MinCruiseSpeed = 0, -- Zero idle drift: 0 throttle = clean station-keeping hover

	-- Acceleration & drag
	AccelRate = 240,
	DecelRate = 195,
	PulseAccelRate = 1250,
	AtmoDragCoeff = 0.0012,

	-- Attitude & RCS
	PitchYawRate = 1.65,
	RollRate = 2.25,
	AutoLevelStrength = 2.4,
	AutoLevelAltitude = 650,
	SteerDeadzone = 0.08,
	SteerMaxRadius = 0.42,

	-- Atmospheric heating / re-entry plasma
	ReentryHeatThreshold = 0.16,
	ReentrySpeedRef = 175,
	ReentryHeatRiseRate = 1.85,
	ReentryHeatCoolRate = 1.15,

	-- Landing, takeoff & gear
	MaxLandingAltitude = 240,
	MaxLandingSlopeDeg = 38,
	LandingOffsetY = 5.2, -- Matches deployed Vanguard MK-II landing gear footpads
	TakeoffHeight = 24,
	TakeoffDuration = 0.9,
	LandingDuration = 1.45,
	GearAutoDeployAltitude = 140,
	GearAutoDeployMaxSpeed = 165,

	-- Articulated animation speeds & limits
	GearAnimSpeed = 4.2,
	CanopyAnimSpeed = 4.8,
	RampAnimSpeed = 4.5,
	GimbalMaxAngleDeg = 18,
	StickMaxAngleDeg = 22,
	StrobePeriod = 1.6,

	-- Boarding, recall & exit
	BoardRange = 28,
	RecallRange = 600,
	RecallForwardOffset = 30,
	ExitOffset = Vector3.new(11, 2.5, 0),

	-- Physics constraint limits
	LinearVelocityMaxForce = 1.5e7,
	AlignOrientationMaxTorque = 1.5e7,
	AlignOrientationResponsiveness = 18,

	-- Camera
	CameraBaseFOV = 70,
	CameraPulseFOV = 98,
	CameraOffset = Vector3.new(0, 9.5, 29),
	CameraLookAhead = 28,
	CameraStiffness = 8.5,
	CockpitGForceLag = 0.32,
}

return table.freeze(ShipConfig)
