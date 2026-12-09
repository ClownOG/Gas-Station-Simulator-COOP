-- Gas Station Simulator Co-op Engine & Synchronization Layer
-- Game: Gas Station Simulator (UE 4.27.2)
-- Build: Steam 22000268 / GSS2-Win64-Shipping.exe
-- Lead Architect & Creator: Nithin Kumar (@Nithinkumaru777)
-- GitHub: https://github.com/Nithinkumaru777/GasStationCoop

if not Print then Print = print end

local ModName = "GasStationCoop"
print(string.format("[%s] Initializing Co-op Engine v2.0 for Gas Station Simulator...", ModName))

local UEHelpers = nil
local status, res = pcall(require, "UEHelpers")
if status then
    UEHelpers = res
else
    print(string.format("[%s] WARNING: UEHelpers could not be required directly: %s", ModName, tostring(res)))
end

local function Log(msg)
    print(string.format("[%s] %s", ModName, tostring(msg)))
end

local function SafeExec(fn)
    ExecuteInGameThread(function()
        local s, err = pcall(fn)
        if not s then
            Log("ERROR: " .. tostring(err))
        end
    end)
end

local function IsObjValid(obj)
    if not obj then return false end
    local ok, v = pcall(function() return obj:IsValid() end)
    return ok and v == true
end

local function IsWorldTearingDown(w)
    if not IsObjValid(w) then return true end
    local td = false
    pcall(function() td = (w.bIsTearingDown == true) end)
    return td
end

local function IsActorAlive(actor)
    if not IsObjValid(actor) then return false end
    local destroying = false
    pcall(function() destroying = (actor.bActorIsBeingDestroyed == true) end)
    return not destroying
end

local GetLocalPlayer -- defined below; the player's own world is the only reliable "current" world
local CachedWorld = nil
local CachedWorldIsMenu = false
local LastWorldScanClock = -10.0
local CachedKismet = nil
local CachedQuestSubsystem = nil
local LastQuestSubScanClock = -10.0
local CachedSkyActor = nil
local LastSkyScanClock = -10.0
local CachedMenuWidget = nil
local LastMenuScanClock = -10.0
local MenuFirstSeenClock = nil
local CachedFuelStations = nil
local LastFuelStationScanClock = -10.0
local CachedCarWashes = nil
local LastCarWashScanClock = -10.0
local CachedCashShops = nil
local LastCashShopScanClock = -10.0

local function GetCurrentWorld()
    -- FindAllOf("World") also returns the menu world still waiting for GC, which made the
    -- host think it never left the menu and re-run "open DemoMapka" every 8 seconds.
    local player = GetLocalPlayer()
    if IsActorAlive(player) then
        local ok, w = pcall(function() return player:GetWorld() end)
        if ok and IsObjValid(w) and not IsWorldTearingDown(w) then
            CachedWorld = w
            CachedWorldIsMenu = false
            return w
        end
    end
    if IsObjValid(CachedWorld) and not IsWorldTearingDown(CachedWorld) then
        return CachedWorld
    end
    CachedWorld = nil
    local now = os.clock()
    if now - LastWorldScanClock < 1.0 then
        return nil
    end
    LastWorldScanClock = now
    local worlds = nil
    pcall(function() worlds = FindAllOf("World") end)
    if worlds and #worlds > 0 then
        for _, w in ipairs(worlds) do
            local full = nil
            if IsObjValid(w) and not IsWorldTearingDown(w) then
                pcall(function() full = w:GetFullName() end)
            end
            if full and not full:find("World /Engine/") then
                CachedWorld = w
                CachedWorldIsMenu = (full:lower():find("menu") ~= nil)
                return w
            end
        end
    end
    return nil
end

local function EnsureNetDir()
    local probe = io.open("net/.dircheck", "w")
    if probe then
        probe:close()
        os.remove("net/.dircheck")
        return
    end
    os.execute("cmd /c if not exist net mkdir net")
end
EnsureNetDir()

-- ============================================================
-- Profile & Role Management
-- ============================================================
local Role = nil
local LocalName = "Player"
local LocalChar = "biker"
local ShouldAutoLoadLevel = false
local LevelAttemptCount = 0
local LevelLoadInProgress = false
local LevelLoadStartTime = 0
local LevelLoadExhausted = false

local function ConsumeAutoLoadFlag()
    local flag = io.open("net/autoload.flag", "r")
    if flag then
        flag:close()
        os.remove("net/autoload.flag")
        ShouldAutoLoadLevel = true
        LevelAttemptCount = 0
        LevelLoadInProgress = false
        LevelLoadExhausted = false
        return true
    end
    return false
end

local function ReadLocalProfile()
    local prevRole = Role
    local f_role = io.open("net/role.txt", "r") or io.open("role.txt", "r") or io.open("Mods/GasStationCoop/role.txt", "r")
    if f_role then
        local c = f_role:read("*all")
        f_role:close()
        if c then
            local r = c:match("(%a+)")
            if r and (r == "host" or r == "guest") then
                Role = r
            end
        end
    end

    local f_name = io.open("net/player_name.txt", "r") or io.open("player_name.txt", "r")
    if f_name then
        local c = f_name:read("*line")
        f_name:close()
        if c and c:match("%S+") then LocalName = c:match("^%s*(.-)%s*$") end
    end

    local f_char = io.open("net/character.txt", "r") or io.open("character.txt", "r")
    if f_char then
        local c = f_char:read("*line")
        f_char:close()
        if c and c:match("%a+") then LocalChar = c:match("(%a+)") end
    end

    if ConsumeAutoLoadFlag() or (prevRole ~= nil and Role ~= prevRole) then
        ShouldAutoLoadLevel = true
        LevelAttemptCount = 0
        LevelLoadInProgress = false
        LevelLoadExhausted = false
    end
end
ReadLocalProfile()

local function LockAndSetRole(wanted)
    if Role == wanted then return true end
    Role = wanted
    Log(string.format("[ROLE] Role locked to '%s'", Role))

    local paths = {"net/role.txt", "role.txt", "Mods/GasStationCoop/role.txt"}
    for _, p in ipairs(paths) do
        local f = io.open(p, "w")
        if f then
            f:write(Role .. "\n")
            f:close()
        end
    end
    return true
end

-- ============================================================
-- Network Relay Activation (Background UDP State Broker)
-- ============================================================
local RelayLaunched = ShouldAutoLoadLevel -- play_coop.py already spawns gss_relay.py when autoload.flag is set
local ActiveRelaySignature = nil

local function StartHostRelay()
    if ActiveRelaySignature == "host" then return end
    ActiveRelaySignature = "host"
    RelayLaunched = true
    Log("[CO-OP] Starting host relay on UDP port 7777...")
    EnsureNetDir()
    os.execute('start "" /b pythonw "gss_relay.py" --mode host --port 7777 --netdir "net"')
end

local function StartGuestRelay(targetIP)
    local ip = targetIP or "127.0.0.1"
    local sig = "client:" .. ip
    if ActiveRelaySignature == sig then return end
    ActiveRelaySignature = sig
    RelayLaunched = true
    Log(string.format("[CO-OP] Starting client relay connecting to %s:7777...", ip))
    EnsureNetDir()
    local f = io.open("net/host_ip.txt", "w")
    if f then f:write(ip .. "\n") f:close() end
    os.execute(string.format('start "" /b pythonw "gss_relay.py" --mode client --connect %s --port 7777 --netdir "net"', ip))
end

local function EnsureBackgroundRelay()
    if RelayLaunched then return end
    if Role ~= "host" and Role ~= "guest" then return end
    RelayLaunched = true
    EnsureNetDir()
    os.execute('start "" /b pythonw "gss_relay.py" --mode auto --port 7777 --netdir "net"')
end

-- ============================================================
-- Peer State & Live Handshake Inspection
-- ============================================================
local IsPeerConnected = false
local RemotePlayerName = "Partner"
local RemotePlayerRole = "GUEST"
local RemotePlayerChar = "delivery"
local LastPeerCheckClock = -10.0

local function SanitizeAsciiLabel(raw, fallback)
    if not raw then return fallback end
    local cleaned = raw:gsub("[%c]", ""):gsub("[^%w%s%._%-]", ""):match("^%s*(.-)%s*$")
    if not cleaned or cleaned == "" then return fallback end
    return cleaned
end

local function CheckPeerStatus()
    local now = os.clock()
    if now - LastPeerCheckClock < 0.75 then return IsPeerConnected end
    LastPeerCheckClock = now

    local f = io.open("net/peer.state", "r")
    if not f then
        IsPeerConnected = false
        return false
    end

    local content = f:read("*all")
    f:close()
    if not content or content == "" then
        IsPeerConnected = false
        return false
    end

    local connected = content:match("CONNECTED=(%d)")
    local role = content:match("ROLE=(%a+)")
    local name = content:match("NAME=([^\r\n]+)")
    local char_id = content:match("CHAR=(%a+)")

    if connected == "1" then
        IsPeerConnected = true
        if role then RemotePlayerRole = role:upper() end
        if name and name ~= "" then RemotePlayerName = SanitizeAsciiLabel(name, "Partner") end
        if char_id and char_id ~= "" then RemotePlayerChar = char_id end
    else
        IsPeerConnected = false
    end

    return IsPeerConnected
end

-- ============================================================
-- World & Player Helpers
-- ============================================================
local CachedLocalPlayer = nil
local LastLocalPlayerScanClock = -10.0
GetLocalPlayer = function()
    if IsActorAlive(CachedLocalPlayer) then
        local w = nil
        pcall(function() w = CachedLocalPlayer:GetWorld() end)
        if IsObjValid(w) and not IsWorldTearingDown(w) then
            return CachedLocalPlayer
        end
    end
    CachedLocalPlayer = nil
    local now = os.clock()
    if now - LastLocalPlayerScanClock < 1.0 then
        return nil
    end
    LastLocalPlayerScanClock = now
    -- Only accept the pawn that lives in the station map (stale pawns from a torn-down world don't count)
    local pawns = nil
    pcall(function() pawns = FindAllOf("PlayerCharacter_BP_C") end)
    for _, p in ipairs(pawns or {}) do
        if IsActorAlive(p) then
            local full = nil
            local w = nil
            pcall(function()
                full = p:GetFullName()
                w = p:GetWorld()
            end)
            if full and full:lower():find("demomapka") and IsObjValid(w) and not IsWorldTearingDown(w) then
                CachedLocalPlayer = p
                break
            end
        end
    end
    return CachedLocalPlayer
end

local function InvalidateWorldCaches()
    CachedLocalPlayer = nil
    CachedWorld = nil
    CachedWorldIsMenu = false
    CachedQuestSubsystem = nil
    CachedSkyActor = nil
    CachedMenuWidget = nil
    MenuFirstSeenClock = nil
    CachedFuelStations = nil
    CachedCarWashes = nil
    CachedCashShops = nil
end

local function IsInGameplayWorld()
    return GetLocalPlayer() ~= nil
end

local function GetLocalController()
    local player = GetLocalPlayer()
    if not IsActorAlive(player) then return nil end
    local pc = nil
    pcall(function() pc = player.Controller end)
    if IsObjValid(pc) then return pc end
    return nil
end

-- ============================================================
-- Character Archetype Assets & Mesh Paths
-- ============================================================
local CharacterMeshes = {
    biker = {
        name = "Route 66 Biker",
        body = "/Game/Assets/Characters/Biker/biker_body_SK.biker_body_SK",
        head = "/Game/Assets/Characters/Biker/Biker_head_SK.Biker_head_SK",
        bp = "/Game/Assets/Characters/Blueprints/Biker/Biker_ActorBp.Biker_ActorBp_C"
    },
    delivery = {
        name = "Fuel Delivery Specialist",
        body = "/Game/Assets/Characters/NewBaseMesh/DeliveryGuys/SK_Ma_GasolineDelivery_T.SK_Ma_GasolineDelivery_T"
    },
    worker = {
        name = "Station Worker",
        body = "/Game/Assets/Characters/NewBaseMesh/DeliveryGuys/SK_GasolineDelivery_B.SK_GasolineDelivery_B"
    },
    party = {
        name = "Route 66 Party Guy",
        body = "/Game/Assets/Characters/NewBaseMesh/Party/SK_Ma_BusParty_10.SK_Ma_BusParty_10"
    }
}

-- Candidates per state; the first whose Skeleton matches the puppet mesh wins (a mismatch renders as a T-pose)
local AnimCandidates = {
    walk = {
        "/Game/Assets/Characters/NewBaseMesh/Animations/Movement/WalkFwdLoop.WalkFwdLoop",
        "/Game/Assets/Characters/Animations/NPCs/Movement/Cleaning/IPC/BaseNPC_Walk_F_IP_02.BaseNPC_Walk_F_IP_02",
        "/Game/Assets/Characters/NewBaseMesh/Animations/Party/ma_DancePeople_Walk_01_anim.ma_DancePeople_Walk_01_anim",
    },
    idle = {
        "/Game/Assets/Characters/NewBaseMesh/Animations/Idles/Idle_01_LookAround.Idle_01_LookAround",
        "/Game/Assets/Characters/Animations/NPCs/Movement/Cleaning/IPC/BaseNPC_Standing_Idle_00.BaseNPC_Standing_Idle_00",
        "/Game/Assets/Characters/Animations/NPCs/Movement/IPC/Idle_01_LookAround.Idle_01_LookAround",
    },
}
-- Used when no candidate fits the chosen archetype's skeleton
local FALLBACK_BODY = "/Game/Assets/Characters/NewBaseMesh/DeliveryGuys/SK_Ma_GasolineDelivery_T.SK_Ma_GasolineDelivery_T"

-- Height of the floating name tag above the puppet's feet (tuning knob).
local NAMETAG_HEIGHT = 232.0

-- StaticFindObject only sees assets already in memory; LoadAsset pulls them from the pak.
local function FindOrLoad(path)
    local o = StaticFindObject(path)
    if (not o or not o:IsValid()) and LoadAsset then
        pcall(function() o = LoadAsset(path) end)
    end
    if o and o:IsValid() then return o end
    Log("[CO-OP] Asset not found: " .. path)
    return nil
end

local function SkeletonName(obj)
    local name = nil
    pcall(function() name = obj.Skeleton:GetFullName() end)
    return name
end

local function PickAnim(list, meshSkel)
    for _, path in ipairs(list) do
        local anim = FindOrLoad(path)
        if anim and SkeletonName(anim) == meshSkel then return anim end
    end
    return nil
end

-- ============================================================
-- Crash-Proof Actor Spawner (No Cheat Commands)
-- ============================================================
local function SpawnActorFromClass(World, ActorClass, loc, rot)
    if IsWorldTearingDown(World) or not IsObjValid(ActorClass) then
        return nil
    end

    local spawned = nil

    -- 1. Try native UE4SS World:SpawnActor
    pcall(function()
        if World.SpawnActor then
            spawned = World:SpawnActor(ActorClass, loc, rot)
        end
    end)
    if IsActorAlive(spawned) then return spawned end

    -- 2. Try GameplayStatics BeginSpawningActorFromClass
    pcall(function()
        local GPStatics = StaticFindObject("/Script/Engine.Default__GameplayStatics")
        if IsObjValid(GPStatics) then
            local transform = {
                Rotation = { X = 0.0, Y = 0.0, Z = 0.0, W = 1.0 },
                Translation = { X = loc.X, Y = loc.Y, Z = loc.Z },
                Scale3D = { X = 1.0, Y = 1.0, Z = 1.0 }
            }
            local actor = GPStatics:BeginSpawningActorFromClass(World, ActorClass, transform, false, nil)
            if IsObjValid(actor) then
                spawned = GPStatics:FinishSpawningActor(actor, transform)
            end
        end
    end)

    if IsActorAlive(spawned) then return spawned end
    return nil
end

-- ============================================================
-- 3D Character Puppet & Floating Name Tag Layer
-- ============================================================
local PuppetActor = nil
local NameTagActor = nil
local PuppetSkelComp = nil
local PuppetHeadComp = nil
local CachedWalkAnim = nil
local CachedIdleAnim = nil
local IsPuppetWalking = false
local LastPuppetMoveClock = 0.0
local LastPuppetStepClock = 0.0
local PuppetTargetX, PuppetTargetY, PuppetTargetZ = nil, nil, nil
local PuppetTargetPitch, PuppetTargetYaw, PuppetTargetRoll = 0.0, 0.0, 0.0
local PuppetCurX, PuppetCurY, PuppetCurZ = nil, nil, nil
local PuppetCurPitch, PuppetCurYaw, PuppetCurRoll = 0.0, 0.0, 0.0
local LastPuppetNameTagLabel = nil
local LastPuppetNameTagRole = nil
local LastSpawnAttempt = 0
-- Height of the mesh pivot (feet) above the actor root; Biker_ActorBp's Body is offset inside the BP
local PuppetMeshOffsetZ = 0.0

local function ResetPuppetState()
    PuppetActor = nil
    NameTagActor = nil
    PuppetSkelComp = nil
    PuppetHeadComp = nil
    CachedWalkAnim = nil
    CachedIdleAnim = nil
    IsPuppetWalking = false
    LastPuppetMoveClock = 0.0
    LastPuppetStepClock = 0.0
    PuppetTargetX, PuppetTargetY, PuppetTargetZ = nil, nil, nil
    PuppetTargetPitch, PuppetTargetYaw, PuppetTargetRoll = 0.0, 0.0, 0.0
    PuppetCurX, PuppetCurY, PuppetCurZ = nil, nil, nil
    PuppetCurPitch, PuppetCurYaw, PuppetCurRoll = 0.0, 0.0, 0.0
    LastPuppetNameTagLabel = nil
    LastPuppetNameTagRole = nil
    PuppetMeshOffsetZ = 0.0
end

local function LerpAngle(a, b, f)
    return a + ((b - a + 180) % 360 - 180) * f
end

local function ConfigurePuppetMeshComp(comp, visible)
    if not IsObjValid(comp) then return end
    pcall(function() comp:SetCollisionEnabled(0) end)
    pcall(function() comp.bHiddenInGame = not visible end)
    pcall(function() comp:SetHiddenInGame(not visible, true) end)
    pcall(function() comp:SetVisibility(visible, true) end)
    pcall(function() comp.VisibilityBasedAnimTickOption = 0 end)
    pcall(function() comp:SetComponentTickEnabled(visible) end)
end

local function PlaySkeletalAnimLoop(skComp, anim, head)
    if not IsObjValid(skComp) or not IsObjValid(anim) then return end
    ConfigurePuppetMeshComp(skComp, true)
    if IsObjValid(head) then
        ConfigurePuppetMeshComp(head, true)
        pcall(function() head:SetMasterPoseComponent(skComp, true) end)
    end
    pcall(function() skComp:SetAnimationMode(1) end)
    pcall(function() skComp:PlayAnimation(anim, true) end)
    pcall(function() skComp:Play(true) end)
end

local function ApplyNameTagPresentation(tr)
    if not IsObjValid(tr) then return end
    local label = string.format("%s [%s]", SanitizeAsciiLabel(RemotePlayerName, "Partner"), RemotePlayerRole or "GUEST")
    if LastPuppetNameTagLabel ~= label then
        LastPuppetNameTagLabel = label
        pcall(function() tr:SetText(label) end)
    end
    if LastPuppetNameTagRole ~= RemotePlayerRole then
        LastPuppetNameTagRole = RemotePlayerRole
        if RemotePlayerRole == "HOST" then
            pcall(function() tr:SetTextRenderColor({R = 255, G = 210, B = 40, A = 255}) end) -- Warm Gold
        else
            pcall(function() tr:SetTextRenderColor({R = 30, G = 220, B = 255, A = 255}) end) -- Neon Cyan
        end
    end
end

local function SpawnRemotePuppet(World, loc, rot)
    if IsWorldTearingDown(World) then return nil end

    CheckPeerStatus()
    local charKey = RemotePlayerChar or "biker"
    local charDef = CharacterMeshes[charKey] or CharacterMeshes["biker"]
    Log(string.format("[CO-OP] Spawning remote puppet for %s [Archetype: %s]...", RemotePlayerName, charDef.name))

    -- 1. Try spawning Biker BP if archetype is biker
    local newPuppet = nil
    if charKey == "biker" and charDef.bp then
        local bpClass = StaticFindObject(charDef.bp)
        if IsObjValid(bpClass) then
            newPuppet = SpawnActorFromClass(World, bpClass, loc, rot)
        end
    end

    -- 2. General fallback: Spawn SkeletalMeshActor with explicit full-body mesh
    if not IsActorAlive(newPuppet) then
        local skClass = StaticFindObject("/Script/Engine.SkeletalMeshActor")
        if IsObjValid(skClass) then
            newPuppet = SpawnActorFromClass(World, skClass, loc, rot)
        end
    end

    if not IsActorAlive(newPuppet) then
        Log("[CO-OP ERROR] Could not spawn PuppetActor!")
        return nil
    end

    -- 3. Configure meshes, visibility, and ticking so animations never freeze in A-pose
    local resolvedSkComp = nil
    local resolvedHead = nil
    pcall(function()
        newPuppet:SetActorEnableCollision(false)
        pcall(function() newPuppet:SetActorHiddenInGame(false) end)
        pcall(function() newPuppet.bHidden = false end)
        -- Keep actor tick enabled so SkeletalMeshComponent / MasterPoseComponent evaluate animations
        pcall(function() newPuppet:SetActorTickEnabled(true) end)
        pcall(function()
            if IsObjValid(newPuppet.CharacterMovement) then
                newPuppet.CharacterMovement:SetComponentTickEnabled(false)
                newPuppet.CharacterMovement:Deactivate()
            end
        end)

        local skComp = newPuppet.SkeletalMeshComponent or newPuppet.Body or newPuppet.Mesh
        if IsObjValid(skComp) then
            resolvedSkComp = skComp
            ConfigurePuppetMeshComp(skComp, true)
            local bodyMesh = FindOrLoad(charDef.body)
            if IsObjValid(bodyMesh) then
                skComp:SetSkeletalMesh(bodyMesh, true)
            end
            skComp:SetWorldScale3D({X = 1.0, Y = 1.0, Z = 1.0})

            -- Biker's head is a separate skeletal mesh: make it visible and follow the body's pose
            local head = newPuppet.Head
            local headActive = false
            if IsObjValid(head) then
                ConfigurePuppetMeshComp(head, true)
                pcall(function() head:SetMasterPoseComponent(skComp, true) end)
                headActive = true
            end

            -- Pick animations built for this mesh's skeleton
            local meshSkel = SkeletonName(skComp.SkeletalMesh)
            CachedIdleAnim = PickAnim(AnimCandidates.idle, meshSkel)
            CachedWalkAnim = PickAnim(AnimCandidates.walk, meshSkel)
            if not CachedIdleAnim then
                local fallback = FindOrLoad(FALLBACK_BODY)
                if IsObjValid(fallback) then
                    Log(string.format("[CO-OP] No animation fits skeleton %s; switching puppet body to %s", tostring(meshSkel), FALLBACK_BODY))
                    skComp:SetSkeletalMesh(fallback, true)
                    if IsObjValid(head) then
                        ConfigurePuppetMeshComp(head, false)
                        headActive = false
                    end
                    meshSkel = SkeletonName(fallback)
                    CachedIdleAnim = PickAnim(AnimCandidates.idle, meshSkel)
                    CachedWalkAnim = PickAnim(AnimCandidates.walk, meshSkel)
                end
            end
            if headActive then resolvedHead = head end
            CachedWalkAnim = CachedWalkAnim or CachedIdleAnim
            IsPuppetWalking = false
            Log(string.format("[CO-OP] Puppet skeleton %s | idle=%s walk=%s", tostring(meshSkel),
                IsObjValid(CachedIdleAnim) and CachedIdleAnim:GetFullName() or "NONE",
                IsObjValid(CachedWalkAnim) and CachedWalkAnim:GetFullName() or "NONE"))
            if IsObjValid(CachedIdleAnim) then
                PlaySkeletalAnimLoop(skComp, CachedIdleAnim, resolvedHead)
            end
        end
    end)

    PuppetMeshOffsetZ = 0.0
    pcall(function()
        local skComp = resolvedSkComp or newPuppet.SkeletalMeshComponent or newPuppet.Body
        if IsObjValid(skComp) then
            PuppetMeshOffsetZ = skComp:K2_GetComponentLocation().Z - newPuppet:K2_GetActorLocation().Z
        end
    end)

    PuppetActor = newPuppet
    PuppetSkelComp = resolvedSkComp
    PuppetHeadComp = resolvedHead
    LastPuppetNameTagLabel = nil
    LastPuppetNameTagRole = nil

    local pName = "Puppet"
    pcall(function() pName = PuppetActor:GetFullName() end)
    Log(string.format("[CO-OP] Remote puppet successfully spawned: %s (mesh Z offset %.1f)", pName, PuppetMeshOffsetZ))

    -- 4. Spawn 3D World Name Tag above Puppet's head
    local tagClass = StaticFindObject("/Script/Engine.TextRenderActor")
    if IsObjValid(tagClass) then
        local tagLoc = { X = loc.X, Y = loc.Y, Z = loc.Z + NAMETAG_HEIGHT }
        NameTagActor = SpawnActorFromClass(World, tagClass, tagLoc, rot)
        if IsActorAlive(NameTagActor) then
            pcall(function()
                NameTagActor:SetActorEnableCollision(false)
                pcall(function() NameTagActor:SetActorTickEnabled(false) end)
                local tr = NameTagActor.TextRender
                if IsObjValid(tr) then
                    tr:SetWorldSize(20.0)
                    tr:SetHorizontalAlignment(1) -- Center
                    tr:SetVerticalAlignment(1)   -- Center
                    ApplyNameTagPresentation(tr)
                end
            end)
            local tName = "TextRenderActor"
            pcall(function() tName = NameTagActor:GetFullName() end)
            Log(string.format("[CO-OP] 3D Name Tag created: %s", tName))
        end
    end

    return PuppetActor
end

-- ============================================================
-- Transform Sync & Animation Driver (Crash-Proof)
-- ============================================================
local LastSentX, LastSentY, LastSentZ, LastSentYaw = nil, nil, nil, nil
local LastStateWriteClock = -10.0

local function SyncLocalPlayerState()
    if not CheckPeerStatus() then return end
    local player = GetLocalPlayer()
    if not IsActorAlive(player) then return end

    local loc, rot = nil, nil
    pcall(function()
        loc = player:K2_GetActorLocation()
        rot = player:K2_GetActorRotation()
    end)
    if not loc or not rot then return end

    local now = os.clock()
    if LastSentX then
        local moved = math.abs(loc.X - LastSentX) + math.abs(loc.Y - LastSentY) + math.abs(loc.Z - LastSentZ)
        local turned = math.abs(rot.Yaw - LastSentYaw)
        if moved < 0.25 and turned < 0.25 and (now - LastStateWriteClock < 0.35) then
            return
        end
    end

    -- Actor location is the capsule centre; send feet position so the puppet stands on the ground
    local halfHeight = 0.0
    pcall(function()
        if IsObjValid(player.CapsuleComponent) then
            halfHeight = player.CapsuleComponent:GetScaledCapsuleHalfHeight()
        end
    end)

    LastSentX, LastSentY, LastSentZ, LastSentYaw = loc.X, loc.Y, loc.Z, rot.Yaw
    LastStateWriteClock = now

    local stateStr = string.format("%.2f %.2f %.2f %.2f %.2f %.2f", loc.X, loc.Y, loc.Z - halfHeight, rot.Pitch, rot.Yaw, rot.Roll)
    local f = io.open("net/local_player.state", "w")
    if f then
        f:write(stateStr)
        f:close()
    end
end

local function ReadRemotePuppetTarget()
    if not CheckPeerStatus() or not IsInGameplayWorld() then return end
    local f = io.open("net/remote_player.state", "r")
    if not f then return end
    local line = f:read("*line")
    f:close()
    if not line or line == "" then return end

    local x, y, z, pitch, yaw, roll = line:match("([%d.-]+)%s+([%d.-]+)%s+([%d.-]+)%s+([%d.-]+)%s+([%d.-]+)%s+([%d.-]+)")
    if not x then return end

    x, y, z = tonumber(x), tonumber(y), tonumber(z)
    pitch, yaw, roll = tonumber(pitch), tonumber(yaw), tonumber(roll)
    if not x or not y or not z or not pitch or not yaw or not roll then return end

    local World = GetCurrentWorld()
    if IsWorldTearingDown(World) then return end

    -- Lazy spawn remote puppet if not present
    if not IsActorAlive(PuppetActor) then
        ResetPuppetState()
        local now = os.time()
        if IsInGameplayWorld() and (now - LastSpawnAttempt >= 2) then
            LastSpawnAttempt = now
            SpawnRemotePuppet(World, {X = x, Y = y, Z = z}, {Pitch = pitch, Yaw = yaw, Roll = roll})
        end
    elseif IsActorAlive(NameTagActor) then
        pcall(function()
            local tr = NameTagActor.TextRender
            if IsObjValid(tr) then ApplyNameTagPresentation(tr) end
        end)
    end

    PuppetTargetX, PuppetTargetY, PuppetTargetZ = x, y, z
    PuppetTargetPitch, PuppetTargetYaw, PuppetTargetRoll = pitch, yaw, roll
    if not PuppetCurX then
        PuppetCurX, PuppetCurY, PuppetCurZ = x, y, z
        PuppetCurPitch, PuppetCurYaw, PuppetCurRoll = pitch, yaw, roll
        LastPuppetStepClock = os.clock()
    end
end

local function InterpolateRemotePuppet()
    if not IsActorAlive(PuppetActor) or not PuppetTargetX or not PuppetCurX then return end

    local now = os.clock()
    local dt = now - LastPuppetStepClock
    if dt <= 0.001 or dt > 0.5 then dt = 0.05 end
    LastPuppetStepClock = now

    local dx = PuppetTargetX - PuppetCurX
    local dy = PuppetTargetY - PuppetCurY
    local dz = PuppetTargetZ - PuppetCurZ
    local dist2D = math.sqrt(dx * dx + dy * dy)
    local dYaw = math.abs((PuppetTargetYaw - PuppetCurYaw + 180) % 360 - 180)

    local prevX, prevY = PuppetCurX, PuppetCurY
    if dist2D > 1200.0 or math.abs(dz) > 600.0 then
        -- Large warp/teleport: snap cleanly instead of sliding across the desert
        PuppetCurX, PuppetCurY, PuppetCurZ = PuppetTargetX, PuppetTargetY, PuppetTargetZ
        PuppetCurPitch, PuppetCurYaw, PuppetCurRoll = PuppetTargetPitch, PuppetTargetYaw, PuppetTargetRoll
    elseif (dx * dx + dy * dy + dz * dz) > 0.04 or dYaw > 0.05 then
        local alpha = math.min(1.0, dt * 12.0)
        PuppetCurX = PuppetCurX + dx * alpha
        PuppetCurY = PuppetCurY + dy * alpha
        PuppetCurZ = PuppetCurZ + dz * alpha
        PuppetCurPitch = LerpAngle(PuppetCurPitch, PuppetTargetPitch, alpha)
        PuppetCurYaw = LerpAngle(PuppetCurYaw, PuppetTargetYaw, alpha)
        PuppetCurRoll = LerpAngle(PuppetCurRoll, PuppetTargetRoll, alpha)

        local newLoc = {X = PuppetCurX, Y = PuppetCurY, Z = PuppetCurZ - PuppetMeshOffsetZ}
        local newRot = {Pitch = PuppetCurPitch, Yaw = PuppetCurYaw, Roll = PuppetCurRoll}
        -- CRITICAL CRASH FIX: Always pass empty table {} for SweepHitResult, NEVER nil!
        pcall(function()
            PuppetActor:K2_SetActorLocationAndRotation(newLoc, newRot, false, {}, false)
        end)
    end

    -- Derive horizontal speed (units/sec) over dt to switch Walk/Idle cleanly
    local stepDx = PuppetCurX - prevX
    local stepDy = PuppetCurY - prevY
    local speed = math.sqrt(stepDx * stepDx + stepDy * stepDy) / dt
    if not IsObjValid(PuppetSkelComp) then
        pcall(function() PuppetSkelComp = PuppetActor.SkeletalMeshComponent or PuppetActor.Body or PuppetActor.Mesh end)
    end
    if not IsObjValid(PuppetHeadComp) then
        pcall(function() PuppetHeadComp = PuppetActor.Head end)
    end
    if IsObjValid(PuppetSkelComp) then
        if speed > 25.0 then
            LastPuppetMoveClock = now
            if not IsPuppetWalking and IsObjValid(CachedWalkAnim) then
                IsPuppetWalking = true
                PlaySkeletalAnimLoop(PuppetSkelComp, CachedWalkAnim, PuppetHeadComp)
            end
        elseif speed < 15.0 and (now - LastPuppetMoveClock) >= 0.25 then
            if IsPuppetWalking and IsObjValid(CachedIdleAnim) then
                IsPuppetWalking = false
                PlaySkeletalAnimLoop(PuppetSkelComp, CachedIdleAnim, PuppetHeadComp)
            end
        end
    end

    -- Keep 3D Floating Billboard Name Tag positioned above head and facing local player
    if IsActorAlive(NameTagActor) then
        local tagLoc = {X = PuppetCurX, Y = PuppetCurY, Z = PuppetCurZ + NAMETAG_HEIGHT}
        local tagYaw = PuppetCurYaw
        local localPlayer = GetLocalPlayer()
        if IsActorAlive(localPlayer) then
            local pLoc = nil
            pcall(function() pLoc = localPlayer:K2_GetActorLocation() end)
            if pLoc then
                local vX = pLoc.X - PuppetCurX
                local vY = pLoc.Y - PuppetCurY
                tagYaw = math.atan(vY, vX) * (180.0 / math.pi)
            end
        end
        pcall(function()
            NameTagActor:K2_SetActorLocationAndRotation(tagLoc, {Pitch = 0.0, Yaw = tagYaw, Roll = 0.0}, false, {}, false)
        end)
    end
end

-- ============================================================
-- Event Synchronization Layer
-- ============================================================
-- The host's world is authoritative for customers, cars and trash (streamed to the guest as proxies).
-- Shared both ways: wallet, questline objectives. Host -> guest: clock/sky.
local function SendEvent(eventLine)
    local f = io.open("net/events.out", "a")
    if f then f:write(eventLine .. "\n") f:close() end
end

local function SendEventsBatch(lines)
    if not lines or #lines == 0 then return end
    local f = io.open("net/events.out", "a")
    if f then
        f:write(table.concat(lines, "\n") .. "\n")
        f:close()
    end
end

local RemoteRegisterLocked = false
local LastSyncedMoney = nil

-- ============================================================
-- Shared Questline Objectives
-- ============================================================
-- Objectives are identified by their Blueprint class path, which is identical in both games
-- (instance names are runtime-generated). Known gap: switching the followed questline looks like a completion.
local LastObjectivePath = nil
local LastObjectiveProgress = -1
local RecentDone = {}       -- objectives this side finished, re-sent periodically (UDP can drop packets)
local PendingRemoteDone = {} -- partner finished these; finish locally as soon as we reach them

-- "ClassName /Game/Path.Asset" -> "/Game/Path.Asset"
local function PathOf(obj)
    if not IsObjValid(obj) then return nil end
    local full = nil
    pcall(function() full = obj:GetFullName() end)
    if not full then return nil end
    return full:match("^%S+%s+(.+)$") or full
end

local function ObjectPath(obj)
    if not IsObjValid(obj) then return nil end
    local cls = nil
    pcall(function() cls = obj:GetClass() end)
    return PathOf(cls)
end

local function ResetQuestTracking()
    LastObjectivePath = nil
    LastObjectiveProgress = -1
end

local function GetActiveObjective()
    if IsObjValid(CachedQuestSubsystem) then
        local obj = nil
        pcall(function()
            local line = CachedQuestSubsystem:GetFollowedQuestLine()
            if IsObjValid(line) then obj = line.ActiveObjective end
        end)
        if IsObjValid(obj) then return obj end
        return nil
    end
    CachedQuestSubsystem = nil
    local now = os.clock()
    if now - LastQuestSubScanClock < 2.0 then return nil end
    LastQuestSubScanClock = now

    local subsystems = nil
    pcall(function() subsystems = FindAllOf("QuestSubsystem") end)
    for _, qs in ipairs(subsystems or {}) do
        if IsObjValid(qs) then
            CachedQuestSubsystem = qs
            local obj = nil
            pcall(function()
                local line = qs:GetFollowedQuestLine()
                if IsObjValid(line) then obj = line.ActiveObjective end
            end)
            if IsObjValid(obj) then return obj end
            return nil
        end
    end
    return nil
end

local function FinishObjectiveFromPartner(obj, path)
    PendingRemoteDone[path] = nil
    Log("[QUEST] Partner completed objective, completing locally: " .. path)
    LastObjectivePath = nil -- don't echo this completion back as our own
    pcall(function() obj:FinishObjective() end)
end

local function SyncQuestLoop()
    local obj = GetActiveObjective()
    local path = obj and ObjectPath(obj) or nil

    if path ~= LastObjectivePath then
        -- The objective we were on is gone: we completed it locally
        if LastObjectivePath and not PendingRemoteDone[LastObjectivePath] then
            table.insert(RecentDone, LastObjectivePath)
            if #RecentDone > 5 then table.remove(RecentDone, 1) end
            SendEvent("OBJ_DONE " .. LastObjectivePath)
            Log("[QUEST] Objective completed, shared with partner: " .. LastObjectivePath)
        end
        LastObjectivePath = path
        LastObjectiveProgress = -1
    end
    if not obj then return end

    if PendingRemoteDone[path] then
        FinishObjectiveFromPartner(obj, path)
        return
    end

    -- Countable objectives ("serve 5 customers"): share the higher progress
    local progress = nil
    pcall(function() progress = obj.CurrentProgress end)
    if type(progress) == "number" and progress > LastObjectiveProgress then
        if LastObjectiveProgress >= 0 then SendEvent(string.format("OBJ_PROGRESS %d %s", progress, path)) end
        LastObjectiveProgress = progress
    end
end

local function ResendRecentObjectives()
    for _, p in ipairs(RecentDone) do SendEvent("OBJ_DONE " .. p) end
end

-- Shared wallet: host owns the balance; guest reports its own earnings/spending as deltas
local LastAppliedHostMoney = nil
local function ReportGuestMoneyDelta()
    local pc = GetLocalController()
    if not pc or LastAppliedHostMoney == nil then return end
    local cur = nil
    pcall(function() cur = pc:GetMoney() end)
    if cur and math.abs(cur - LastAppliedHostMoney) >= 0.05 then
        SendEvent(string.format("ADD_MONEY %.2f", cur - LastAppliedHostMoney))
        LastAppliedHostMoney = cur
    end
end

-- ============================================================
-- Host-Authoritative World Replication (customers, cars, trash)
-- ============================================================
-- The host streams every customer, car and trash item (meshes once, transforms at 10 Hz).
-- The guest switches off its own AI spawning, removes its local copies and renders
-- mesh-only proxies that follow the host's actors.
local ENTITY_KINDS = {
    {kind = "npc", class = "AICharacterBase", comp = "SkeletalMeshComponent", meshProp = "SkeletalMesh", maxParts = 6},
    {kind = "car", class = "GSSWheeledVehicle", comp = "SkeletalMeshComponent", meshProp = "SkeletalMesh", maxParts = 3},
    {kind = "trash", class = "TrashItemBase", comp = "StaticMeshComponent", meshProp = "StaticMesh", maxParts = 1},
}
local MAX_ENTITIES = 80   -- keeps ENT_ROSTER under the relay's 4 KB receive buffer
local MAX_LINE = 1200     -- one event line = one UDP datagram; stay under a typical MTU
local HostEntities = {}   -- id -> {actor, kind, comp, meshes, last, announced}
local HostEntityCount = 0
local Proxies = {}        -- id -> {kind, meshes, parts, body, target, cur, idle, walk, walking, still}

local function ActorId(actor)
    local id = nil
    pcall(function() id = actor:GetFName():ToString() end)
    return id
end

-- The player's own trucks (Rudy/Towy) are local to each world and never replicated or removed
local function PlayerVehicleSet()
    local set = {}
    local vehicles = nil
    pcall(function() vehicles = FindAllOf("PlayerVehicle") end)
    for _, v in ipairs(vehicles or {}) do
        if IsActorAlive(v) then
            local full = nil
            pcall(function() full = v:GetFullName() end)
            if full then set[full] = true end
        end
    end
    return set
end

local function EachEntityActor(fn)
    local World = GetCurrentWorld()
    if IsWorldTearingDown(World) then return end
    local skipCars = PlayerVehicleSet()
    local lp = GetLocalPlayer()
    local pc = GetLocalController()
    for _, def in ipairs(ENTITY_KINDS) do
        local list = nil
        pcall(function() list = FindAllOf(def.class) end)
        for _, actor in ipairs(list or {}) do
            if IsActorAlive(actor) and actor ~= lp and actor ~= pc then
                local full = nil
                local owner = nil
                local actorWorld = nil
                pcall(function()
                    full = actor:GetFullName()
                    owner = actor:GetOwner()
                    actorWorld = actor:GetWorld()
                end)
                local isPlayerOwned = (owner ~= nil and (owner == lp or owner == pc))
                local inCurWorld = (not IsObjValid(actorWorld)) or (actorWorld == World)
                if full and inCurWorld and not isPlayerOwned and not (def.kind == "car" and skipCars[full]) then
                    fn(actor, def)
                end
            end
        end
    end
end

-- Visible mesh components of an actor (pawn/vehicle Mesh first) and their mesh asset paths
local function CollectMeshes(actor, def)
    local comps, seen = {}, {}
    if not IsActorAlive(actor) then return comps end
    local function add(c)
        if #comps >= def.maxParts or not IsObjValid(c) then return end
        local key = nil
        pcall(function() key = c:GetFullName() end)
        if not key or seen[key] then return end
        local visible = true
        pcall(function() visible = c:IsVisible() end)
        local mesh = nil
        pcall(function() mesh = c[def.meshProp] end)
        if visible and IsObjValid(mesh) then
            local path = PathOf(mesh)
            if path then
                seen[key] = true
                table.insert(comps, {comp = c, path = path})
            end
        end
    end
    pcall(function() add(actor.Mesh) end)
    local compClass = StaticFindObject("/Script/Engine." .. def.comp)
    if IsObjValid(compClass) then
        pcall(function()
            local arr = actor:K2_GetComponentsByClass(compClass)
            if arr then
                arr:ForEach(function(_, elem)
                    local ok, c = pcall(function() return elem:get() end)
                    if ok then add(c) end
                end)
            end
        end)
    end
    return comps
end

local function HostScanEntities()
    local seen = {}
    EachEntityActor(function(actor, def)
        local id = ActorId(actor)
        if not id then return end
        seen[id] = true
        if HostEntities[id] or HostEntityCount >= MAX_ENTITIES then return end
        local comps = CollectMeshes(actor, def)
        if #comps == 0 or not IsObjValid(comps[1].comp) then return end
        local meshes = {}
        for _, c in ipairs(comps) do table.insert(meshes, c.path) end
        HostEntities[id] = {actor = actor, kind = def.kind, comp = comps[1].comp, meshes = meshes}
        HostEntityCount = HostEntityCount + 1
    end)
    local toRemove = {}
    for id, e in pairs(HostEntities) do
        if not seen[id] or not IsActorAlive(e.actor) or not IsObjValid(e.comp) then
            table.insert(toRemove, id)
        end
    end
    for _, id in ipairs(toRemove) do
        HostEntities[id] = nil
        HostEntityCount = math.max(0, HostEntityCount - 1)
        SendEvent("ENT_DEL " .. id)
    end
end

-- Sends the primary mesh component's world transform (already includes the pawn's mesh offset)
local function HostSendTransforms(force)
    local batch = {}
    local chunk, len = {}, 0
    local toRemove = {}
    local function flush()
        if #chunk > 0 then table.insert(batch, "ENTS " .. table.concat(chunk, ";")) end
        chunk, len = {}, 0
    end
    for id, e in pairs(HostEntities) do
        if not IsActorAlive(e.actor) or not IsObjValid(e.comp) then
            table.insert(toRemove, id)
        else
            if not e.announced then
                table.insert(batch, string.format("ENT_NEW %s %s %s", id, e.kind, table.concat(e.meshes, "|")))
                e.announced = true
            end
            local s = nil
            pcall(function()
                local l, r = e.comp:K2_GetComponentLocation(), e.comp:K2_GetComponentRotation()
                if l and r then
                    local last = e.last
                    if force or not last or math.abs(l.X - last.X) + math.abs(l.Y - last.Y) + math.abs(l.Z - last.Z) > 1.0
                        or math.abs(r.Yaw - last.Yaw) > 1.0 then
                        e.last = {X = l.X, Y = l.Y, Z = l.Z, Yaw = r.Yaw}
                        s = string.format("%s %.1f %.1f %.1f %.1f %.1f %.1f", id, l.X, l.Y, l.Z, r.Pitch, r.Yaw, r.Roll)
                    end
                end
            end)
            if s then
                if len + #s + 1 > MAX_LINE then flush() end
                table.insert(chunk, s)
                len = len + #s + 1
            end
        end
    end
    for _, id in ipairs(toRemove) do
        HostEntities[id] = nil
        HostEntityCount = math.max(0, HostEntityCount - 1)
        table.insert(batch, "ENT_DEL " .. id)
    end
    flush()
    SendEventsBatch(batch)
end

-- Every few seconds: full roster + re-announce, so a guest that joined late or lost packets heals
local function HostSendRoster()
    local ids = {}
    for id, e in pairs(HostEntities) do
        if IsActorAlive(e.actor) and IsObjValid(e.comp) then
            table.insert(ids, id)
            e.announced = false
        end
    end
    SendEvent("ENT_ROSTER " .. table.concat(ids, ","))
    HostSendTransforms(true)
end

local function DestroyProxy(p)
    if not p then return end
    for _, a in ipairs(p.parts or {}) do
        if IsActorAlive(a) then
            pcall(function() a:K2_DestroyActor() end)
        end
    end
    p.parts = nil
    p.body = nil
    p.idle = nil
    p.walk = nil
end

local function SpawnProxy(p)
    local World = GetCurrentWorld()
    if IsWorldTearingDown(World) or not p or not p.target then return end
    local t = p.target
    local loc = {X = t.X, Y = t.Y, Z = t.Z}
    local rot = {Pitch = t.Pitch, Yaw = t.Yaw, Roll = t.Roll}
    local isStatic = (p.kind == "trash")
    local cls = StaticFindObject(isStatic and "/Script/Engine.StaticMeshActor" or "/Script/Engine.SkeletalMeshActor")
    if not IsObjValid(cls) then return end
    p.parts = {}
    p.body = nil
    for _, path in ipairs(p.meshes or {}) do
        local mesh = FindOrLoad(path)
        local a = IsObjValid(mesh) and SpawnActorFromClass(World, cls, loc, rot)
        if IsActorAlive(a) then
            pcall(function()
                a:SetActorEnableCollision(false)
                pcall(function() a:SetActorHiddenInGame(false) end)
                pcall(function() a:SetActorTickEnabled(p.kind == "npc") end)
                local c = isStatic and a.StaticMeshComponent or a.SkeletalMeshComponent
                if IsObjValid(c) then
                    pcall(function() c:SetMobility(2) end) -- Movable, or K2_SetActorLocation is ignored
                    pcall(function() c:SetCollisionEnabled(0) end)
                    pcall(function() c.bHiddenInGame = false end)
                    pcall(function() c:SetHiddenInGame(false, true) end)
                    pcall(function() c:SetVisibility(true, true) end)
                    if isStatic then
                        c:SetStaticMesh(mesh)
                    else
                        c:SetSkeletalMesh(mesh, true)
                        pcall(function() c.VisibilityBasedAnimTickOption = 0 end)
                        pcall(function() c:SetComponentTickEnabled(true) end)
                    end
                    -- Extra character parts (head, hair, clothes) follow the body's pose
                    if IsObjValid(p.body) then
                        c:SetMasterPoseComponent(p.body, true)
                    else
                        p.body = c
                    end
                end
            end)
            table.insert(p.parts, a)
        end
    end
    if p.kind == "npc" and IsObjValid(p.body) then
        local skMesh = nil
        pcall(function() skMesh = p.body.SkeletalMesh end)
        local skel = IsObjValid(skMesh) and SkeletonName(skMesh) or nil
        if skel then
            p.idle = PickAnim(AnimCandidates.idle, skel)
            p.walk = PickAnim(AnimCandidates.walk, skel) or p.idle
            if IsObjValid(p.idle) then
                PlaySkeletalAnimLoop(p.body, p.idle, nil)
            end
        end
    end
    p.cur = {X = t.X, Y = t.Y, Z = t.Z, Pitch = t.Pitch, Yaw = t.Yaw, Roll = t.Roll}
    p.walking, p.still = false, 0
end

-- Guest, 20 Hz: smooth proxies toward the host's latest transforms
local function DriveProxies()
    if IsWorldTearingDown(GetCurrentWorld()) then return end
    for _, p in pairs(Proxies) do
        if p.target and not p.parts then SpawnProxy(p) end
        if p.parts and p.cur and p.target then
            local c, t = p.cur, p.target
            local dx, dy, dz = t.X - c.X, t.Y - c.Y, t.Z - c.Z
            local dYaw = math.abs((t.Yaw - c.Yaw + 180) % 360 - 180)
            if math.abs(dx) + math.abs(dy) + math.abs(dz) > 0.05 or dYaw > 0.05 then
                local f = (dx * dx + dy * dy > 1000 * 1000) and 1.0 or 0.35 -- snap on teleports
                c.X, c.Y, c.Z = c.X + dx * f, c.Y + dy * f, c.Z + dz * f
                c.Pitch, c.Yaw, c.Roll = LerpAngle(c.Pitch, t.Pitch, f), LerpAngle(c.Yaw, t.Yaw, f), LerpAngle(c.Roll, t.Roll, f)
                local loc = {X = c.X, Y = c.Y, Z = c.Z}
                local rot = {Pitch = c.Pitch, Yaw = c.Yaw, Roll = c.Roll}
                for _, part in ipairs(p.parts) do
                    if IsActorAlive(part) then
                        pcall(function() part:K2_SetActorLocationAndRotation(loc, rot, false, {}, false) end)
                    end
                end
            end
            if p.kind == "npc" and IsObjValid(p.body) and IsObjValid(p.walk) then
                if dx * dx + dy * dy > 25 then
                    p.still = 0
                    if not p.walking then
                        p.walking = true
                        PlaySkeletalAnimLoop(p.body, p.walk, nil)
                    end
                else
                    p.still = p.still + 1
                    if p.walking and p.still >= 6 and IsObjValid(p.idle) then
                        p.walking = false
                        PlaySkeletalAnimLoop(p.body, p.idle, nil)
                    end
                end
            end
        end
    end
end

local function ClearProxies()
    for id, p in pairs(Proxies) do
        DestroyProxy(p)
        Proxies[id] = nil
    end
end

-- Guest: stop the local AI director and remove everything it already spawned
local LastAiMgrSuppressClock = -20.0
local function SuppressGuestWorld()
    if IsWorldTearingDown(GetCurrentWorld()) then return end
    local now = os.clock()
    if now - LastAiMgrSuppressClock >= 10.0 then
        LastAiMgrSuppressClock = now
        local mgrs = nil
        pcall(function() mgrs = FindAllOf("AIManager") end)
        for _, mgr in ipairs(mgrs or {}) do
            if IsObjValid(mgr) then
                pcall(function() mgr.MaxVehiclesOnMap = 0 end)
                pcall(function() mgr:SetComponentTickEnabled(false) end)
            end
        end
        local sps = nil
        pcall(function() sps = FindAllOf("AISpawnPoint") end)
        for _, sp in ipairs(sps or {}) do
            if IsActorAlive(sp) then
                pcall(function() sp:SetActorTickEnabled(false) end)
            end
        end
    end
    local removed = 0
    EachEntityActor(function(actor)
        if IsActorAlive(actor) then
            local full = ""
            pcall(function() full = actor:GetFullName() end)
            if not full:find("Player") and not full:find("GameMode") and not full:find("GameState") and not full:find("Controller") and not full:find("HUD") then
                pcall(function() actor:K2_DestroyActor() end)
                removed = removed + 1
            end
        end
    end)
    if removed > 0 then Log(string.format("[WORLD] Removed %d local guest actors (host world is authoritative)", removed)) end
end

local function GetCachedSkyActor()
    if CachedSkyActor and CachedSkyActor:IsValid() then
        return CachedSkyActor
    end
    CachedSkyActor = nil
    local now = os.clock()
    if now - LastSkyScanClock < 2.0 then return nil end
    LastSkyScanClock = now
    local sky = FindFirstOf("Ultra_Dynamic_Sky_BP_Paradise_Island_C") or FindFirstOf("Ultra_Dynamic_Sky_BP_C")
    if sky and sky:IsValid() then
        CachedSkyActor = sky
    end
    return CachedSkyActor
end

local function GetCachedStationList(kind)
    local now = os.clock()
    if kind == "fuel" then
        if CachedFuelStations and (now - LastFuelStationScanClock < 10.0) then
            return CachedFuelStations
        end
        LastFuelStationScanClock = now
        CachedFuelStations = FindAllOf("FuelStation_Bp_C") or FindAllOf("FuelStation") or {}
        return CachedFuelStations
    elseif kind == "wash" then
        if CachedCarWashes and (now - LastCarWashScanClock < 10.0) then
            return CachedCarWashes
        end
        LastCarWashScanClock = now
        CachedCarWashes = FindAllOf("CarWash_Building_BP_C") or FindAllOf("CarWash") or {}
        return CachedCarWashes
    elseif kind == "shop" then
        if CachedCashShops and (now - LastCashShopScanClock < 10.0) then
            return CachedCashShops
        end
        LastCashShopScanClock = now
        CachedCashShops = FindAllOf("CashShop") or {}
        return CachedCashShops
    end
    return {}
end

local function HandleCoopEvent(cmd, args)
    do
        if cmd == "MONEY" and Role == "guest" then
            local targetMoney = tonumber(args)
            local pc = GetLocalController()
            if targetMoney and IsObjValid(pc) then
                -- Report our own earnings/spending first so the host balance doesn't erase them
                ReportGuestMoneyDelta()
                local cur = nil
                pcall(function() cur = pc:GetMoney() end)
                if cur then
                    local delta = targetMoney - cur
                    if math.abs(delta) >= 0.05 then
                        pcall(function() pc:Cheat_AddMoney(delta) end)
                    end
                end
                LastAppliedHostMoney = targetMoney
            end

        elseif cmd == "ADD_MONEY" then
            local amount = tonumber(args)
            local pc = GetLocalController()
            if amount and Role == "host" and pc then
                pcall(function() pc:Cheat_AddMoney(amount) end)
            end

        elseif cmd == "OBJ_DONE" then
            local path = args:match("^%s*(%S+)")
            if path and IsInGameplayWorld() then
                local obj = GetActiveObjective()
                if obj and ObjectPath(obj) == path then
                    FinishObjectiveFromPartner(obj, path)
                elseif not PendingRemoteDone[path] then
                    PendingRemoteDone[path] = true
                    Log("[QUEST] Partner completed objective (will apply when reached): " .. path)
                end
            end

        elseif cmd == "OBJ_PROGRESS" then
            local value, path = args:match("^(%d+)%s+(%S+)")
            value = tonumber(value)
            if value and IsInGameplayWorld() then
                local obj = GetActiveObjective()
                if obj and ObjectPath(obj) == path then
                    local cur = 0
                    pcall(function() cur = obj.CurrentProgress end)
                    if value > cur then
                        LastObjectiveProgress = value -- partner's progress, don't echo it back
                        pcall(function() obj:SetObjectiveProgress(value, true) end)
                    end
                end
            end

        elseif cmd == "REGISTER_LOCK" then
            RemoteRegisterLocked = true

        elseif cmd == "REGISTER_UNLOCK" then
            RemoteRegisterLocked = false

        elseif cmd == "FUEL_DONE" then
            Log(string.format("Partner completed fueling: %s", tostring(args)))

        elseif cmd == "ENT_NEW" and Role == "guest" then
            local id, kind, meshes = args:match("^(%S+)%s+(%a+)%s+(%S+)")
            if id and not Proxies[id] then
                local list = {}
                for m in meshes:gmatch("[^|]+") do table.insert(list, m) end
                Proxies[id] = {kind = kind, meshes = list}
            end

        elseif cmd == "ENTS" and Role == "guest" then
            for entry in args:gmatch("[^;]+") do
                local id, x, y, z, p, yw, r = entry:match("^%s*(%S+)%s+([%d.-]+)%s+([%d.-]+)%s+([%d.-]+)%s+([%d.-]+)%s+([%d.-]+)%s+([%d.-]+)")
                local proxy = id and Proxies[id]
                if proxy then
                    proxy.target = {X = tonumber(x), Y = tonumber(y), Z = tonumber(z), Pitch = tonumber(p), Yaw = tonumber(yw), Roll = tonumber(r)}
                end
            end

        elseif cmd == "ENT_DEL" and Role == "guest" then
            local id = args:match("^%s*(%S+)")
            if id and Proxies[id] then
                DestroyProxy(Proxies[id])
                Proxies[id] = nil
            end

        elseif cmd == "ENT_ROSTER" and Role == "guest" then
            local alive = {}
            for id in args:gmatch("[^,%s]+") do alive[id] = true end
            for id, p in pairs(Proxies) do
                if not alive[id] then
                    DestroyProxy(p)
                    Proxies[id] = nil
                end
            end

        elseif (cmd == "GUEST_TRASH" or cmd == "GUEST_ACT") and Role == "host" then
            local id, act = args:match("^%s*(%S+)%s*(%S*)")
            if not act or act == "" then act = "trash" end
            if id then
                local e = HostEntities[id]
                if e and e.actor and e.actor:IsValid() then
                    e.served = e.served or {}
                    if not e.served[act] then
                        local actor = e.actor
                        local actSuccess = false

                        if act == "trash" and e.kind == "trash" then
                            Log("[WORLD] Partner picked up trash: " .. id)
                            pcall(function() actor:K2_DestroyActor() end)
                            e.served[act] = true
                            actSuccess = true

                        elseif (act == "fuel" or act == "car") and e.kind == "car" then
                            Log("[WORLD] Partner fueled vehicle: " .. id)
                            local aLoc = nil
                            pcall(function() if actor.K2_GetActorLocation then aLoc = actor:K2_GetActorLocation() end end)
                            local stations = GetCachedStationList("fuel")
                            local bestStation, bestDistSq = nil, 2500.0 * 2500.0
                            for _, fs in ipairs(stations) do
                                if fs:IsValid() then
                                    local fLoc = nil
                                    pcall(function() if fs.K2_GetActorLocation then fLoc = fs:K2_GetActorLocation() end end)
                                    if fLoc and aLoc then
                                        local dx, dy, dz = fLoc.X - aLoc.X, fLoc.Y - aLoc.Y, fLoc.Z - aLoc.Z
                                        local distSq = dx * dx + dy * dy + dz * dz
                                        if distSq < bestDistSq then
                                            bestDistSq = distSq
                                            bestStation = fs
                                        end
                                    else
                                        bestStation = fs
                                    end
                                end
                            end

                            if bestStation and bestStation:IsValid() then
                                pcall(function()
                                    if bestStation.FinishFuelMiniGame then
                                        bestStation:FinishFuelMiniGame(50.0, 50.0)
                                    elseif bestStation.DebugFinish then
                                        bestStation:DebugFinish()
                                    end
                                end)
                            end

                            pcall(function()
                                local driver = actor.Driver or actor.RequiredCharacter
                                if driver and driver:IsValid() and driver.CurrentActiveTask and driver.CurrentActiveTask:IsValid() then
                                    driver.CurrentActiveTask:TaskFinished()
                                    if driver.BeginFinishTaskCharacter then
                                        driver:BeginFinishTaskCharacter(driver.CurrentActiveTask, 0, "CoopFuel")
                                    end
                                end
                            end)
                            e.served[act] = true
                            actSuccess = true

                        elseif act == "repair" and e.kind == "car" then
                            Log("[WORLD] Partner repaired vehicle: " .. id)
                            pcall(function()
                                if actor.VehiclesParts then
                                    for _, part in ipairs(actor.VehiclesParts) do
                                        if part and part:IsValid() and part.UpdateVehiclePart then
                                            part:UpdateVehiclePart(false, true)
                                        end
                                    end
                                end
                                local driver = actor.Driver or actor.RequiredCharacter
                                if driver and driver:IsValid() and driver.CurrentActiveTask and driver.CurrentActiveTask:IsValid() then
                                    driver.CurrentActiveTask:TaskFinished()
                                    if driver.BeginFinishTaskCharacter then
                                        driver:BeginFinishTaskCharacter(driver.CurrentActiveTask, 0, "CoopRepair")
                                    end
                                end
                            end)
                            e.served[act] = true
                            actSuccess = true

                        elseif act == "wash" and e.kind == "car" then
                            Log("[WORLD] Partner washed vehicle: " .. id)
                            local aLoc = nil
                            pcall(function() if actor.K2_GetActorLocation then aLoc = actor:K2_GetActorLocation() end end)
                            local carWashes = GetCachedStationList("wash")
                            local bestWash, bestDistSq = nil, 2500.0 * 2500.0
                            for _, cw in ipairs(carWashes) do
                                if cw:IsValid() then
                                    local wLoc = nil
                                    pcall(function() if cw.K2_GetActorLocation then wLoc = cw:K2_GetActorLocation() end end)
                                    if wLoc and aLoc then
                                        local dx, dy, dz = wLoc.X - aLoc.X, wLoc.Y - aLoc.Y, wLoc.Z - aLoc.Z
                                        local distSq = dx * dx + dy * dy + dz * dz
                                        if distSq < bestDistSq then
                                            bestDistSq = distSq
                                            bestWash = cw
                                        end
                                    else
                                        bestWash = cw
                                    end
                                end
                            end
                            if bestWash and bestWash:IsValid() and bestWash.OnTrashRemovedFromPump then
                                pcall(function() bestWash:OnTrashRemovedFromPump(0, 0) end)
                            end
                            pcall(function()
                                local driver = actor.Driver or actor.RequiredCharacter
                                if driver and driver:IsValid() and driver.CurrentActiveTask and driver.CurrentActiveTask:IsValid() then
                                    driver.CurrentActiveTask:TaskFinished()
                                    if driver.BeginFinishTaskCharacter then
                                        driver:BeginFinishTaskCharacter(driver.CurrentActiveTask, 0, "CoopWash")
                                    end
                                end
                            end)
                            e.served[act] = true
                            actSuccess = true

                        elseif (act == "checkout" or act == "npc") and e.kind == "npc" then
                            Log("[WORLD] Partner checked out customer: " .. id)
                            pcall(function()
                                local task = actor.CurrentActiveTask
                                if task and task:IsValid() then
                                    task:TaskFinished()
                                    if actor.BeginFinishTaskCharacter then
                                        actor:BeginFinishTaskCharacter(task, 0, "CoopCheckout")
                                    end
                                end
                            end)
                            local aLoc = nil
                            pcall(function() if actor.K2_GetActorLocation then aLoc = actor:K2_GetActorLocation() end end)
                            local shops = GetCachedStationList("shop")
                            local bestShop, bestDistSq = nil, 1000.0 * 1000.0
                            for _, cs in ipairs(shops) do
                                if cs:IsValid() then
                                    local sLoc = nil
                                    pcall(function() if cs.K2_GetActorLocation then sLoc = cs:K2_GetActorLocation() end end)
                                    if sLoc and aLoc then
                                        local dx, dy, dz = sLoc.X - aLoc.X, sLoc.Y - aLoc.Y, sLoc.Z - aLoc.Z
                                        local distSq = dx * dx + dy * dy + dz * dz
                                        if distSq < bestDistSq then
                                            bestDistSq = distSq
                                            bestShop = cs
                                        end
                                    else
                                        bestShop = cs
                                    end
                                end
                            end
                            if bestShop and bestShop:IsValid() then
                                pcall(function()
                                    if bestShop.MiniGameFinish then
                                        bestShop:MiniGameFinish(actor)
                                    elseif bestShop.FinishCashGame then
                                        bestShop:FinishCashGame()
                                    end
                                end)
                            end
                            e.served[act] = true
                            actSuccess = true
                        end

                        if actSuccess then
                            SendEvent("ACT_OK " .. id .. " " .. act)
                        end
                    end
                end
            end

        elseif cmd == "ACT_OK" and Role == "guest" then
            local id, act = args:match("^%s*(%S+)%s*(%S*)")
            if id and act then
                Log(string.format("[CO-OP] Host confirmed action %s on %s", act, id))
            end

        elseif cmd == "TIME" and Role == "guest" then
            local h, m, d, tod, skyTod = args:match("(%-?%d+)%s+(%-?%d+)%s+(%-?%d+)%s+([%d.-]+)%s+([%d.-]+)")
            if not h then return end
            local World = GetCurrentWorld()
            if IsWorldTearingDown(World) then return end
            local gs = nil
            pcall(function() gs = World.GameState end)
            if IsObjValid(gs) then
                pcall(function()
                    gs.TimeStruct = {Minutes = tonumber(m), Hours = tonumber(h), Days = tonumber(d), TimeOfDay = tonumber(tod)}
                end)
            end
            local sky = GetCachedSkyActor()
            local skyVal = tonumber(skyTod)
            if IsObjValid(sky) and skyVal and skyVal >= 0 then
                pcall(function()
                    sky["Animate Time of Day"] = false
                    sky["Time of Day"] = skyVal
                    local fRot = sky["Set Sun and Moon Rotation"]
                    if fRot then fRot(sky) end
                    local fMat = sky["Set Material Variables"]
                    if fMat then fMat(sky) end
                end)
            end

        elseif cmd == "STATION_OPEN" then
            local isOpen = (tonumber(args) == 1)
            local World = GetCurrentWorld()
            local gs = World and World.GameState
            if gs and gs:IsValid() and gs.CloseOpenGasStation then
                pcall(function() gs:CloseOpenGasStation(isOpen) end)
            else
                local worlds = FindAllOf("GSSGameState_BP_C") or FindAllOf("GSSGameState") or {}
                if #worlds > 0 and worlds[1]:IsValid() then
                    pcall(function() worlds[1]:CloseOpenGasStation(isOpen) end)
                end
            end
        end
    end
end

local function ProcessIncomingEvents()
    if not CheckPeerStatus() then return end
    local f = io.open("net/events.in", "r")
    if not f then return end
    local content = f:read("*all")
    f:close()
    if not content or content == "" then return end

    f = io.open("net/events.in", "w")
    if f then f:close() end

    for line in content:gmatch("[^\r\n]+") do
        local cmd, rest = line:match("^(%S+)%s*(.*)$")
        if cmd then
            local s, err = pcall(HandleCoopEvent, cmd, rest)
            if not s then Log("EVENT ERROR: " .. tostring(err)) end
        end
    end
end

-- 1 Hz Host Economy Sync
-- Runs on the game thread (called from the 1 Hz loop's SafeExec)
local EconomyTick = 0
local function SyncEconomyLoop()
    if Role == "guest" then
        ReportGuestMoneyDelta()
        return
    end
    if Role ~= "host" then return end
    local pc = GetLocalController()
    if not pc then return end
    local money = nil
    pcall(function() money = pc:GetMoney() end)
    if not money then return end
    -- Re-send every 5 s even when unchanged so a guest that (re)joins or dropped a packet catches up
    EconomyTick = EconomyTick + 1
    if LastSyncedMoney == nil or math.abs(money - LastSyncedMoney) >= 0.05 or EconomyTick % 5 == 0 then
        LastSyncedMoney = money
        SendEvent(string.format("MONEY %.2f", money))
    end
end

-- 1 Hz Host Clock Sync (GSSGameState.TimeStruct drives the HUD clock, UDS "Time of Day" drives the sun)
local function SyncTimeLoop()
    if Role ~= "host" then return end
    local World = GetCurrentWorld()
    if IsWorldTearingDown(World) then return end
    local gs = nil
    pcall(function() gs = World.GameState end)
    if not IsObjValid(gs) then return end
    local h, m, d, tod = nil, nil, nil, nil
    pcall(function()
        local t = gs.TimeStruct
        if t then
            h, m, d, tod = t.Hours, t.Minutes, t.Days, t.TimeOfDay
        end
    end)
    if h == nil or m == nil or d == nil or tod == nil then return end
    local skyTod = -1.0
    local sky = GetCachedSkyActor()
    if IsObjValid(sky) then
        pcall(function() skyTod = sky["Time of Day"] end)
    end
    SendEvent(string.format("TIME %d %d %d %.3f %.3f", h, m, d, tod, skyTod))
end

-- ============================================================
-- In-Game Status HUD (Real-Time Handshake Feedback)
-- ============================================================
local LastHudBanner = ""
local LastHudPrintClock = -10.0

local function UpdateInGameHUD()
    if not CachedKismet or not CachedKismet:IsValid() then
        CachedKismet = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
    end
    if not CachedKismet or not CachedKismet:IsValid() then return end

    local inGameplay = IsInGameplayWorld()
    if inGameplay and Role ~= "host" and Role ~= "guest" then
        return
    end

    local World = GetCurrentWorld()
    if not World or not World:IsValid() then return end

    local isConnected = CheckPeerStatus()
    local banner = ""
    local color = {R = 0.0, G = 1.0, B = 0.5, A = 1.0}

    if inGameplay then
        if isConnected then
            banner = string.format("CO-OP CONNECTED | Partner: %s [%s] | Route 66 Station Synchronized", RemotePlayerName, RemotePlayerRole)
            color = {R = 0.0, G = 1.0, B = 0.6, A = 1.0}
        elseif Role == "host" then
            banner = "[CO-OP HOST] Waiting for partner to connect on port 7777... (Share your IP!)"
            color = {R = 1.0, G = 0.85, B = 0.2, A = 1.0}
        elseif Role == "guest" then
            banner = "[CO-OP CLIENT] Connecting to Host station..."
            color = {R = 0.2, G = 0.8, B = 1.0, A = 1.0}
        end
    elseif CachedWorldIsMenu then
        if Role == "host" then
            banner = "[CO-OP HOST] Server active on port 7777! Ready to enter station."
            color = {R = 0.0, G = 1.0, B = 0.5, A = 1.0}
        elseif Role == "guest" then
            banner = "[CO-OP CLIENT] Co-op Guest ready! Click Continue/Play or press F8."
            color = {R = 0.2, G = 0.8, B = 1.0, A = 1.0}
        else
            banner = "GAS STATION CO-OP:  [F9] HOST A WORLD   |   [F8] JOIN A WORLD   |   (or click DLC on menu)"
            color = {R = 1.0, G = 0.85, B = 0.2, A = 1.0}
        end
    end

    if banner ~= "" then
        local now = os.clock()
        if banner ~= LastHudBanner or (now - LastHudPrintClock >= 2.5) then
            LastHudBanner = banner
            LastHudPrintClock = now
            pcall(function()
                CachedKismet:PrintString(World, banner, true, false, color, 2.8)
            end)
        end
    end
end

-- ============================================================
-- Robust Multi-Stage Station Level Entry Layer
-- ============================================================
local HasEnteredGameplay = false
local GameplayEnterClock = 0.0
local WORLD_READY_GRACE = 6.0
local MENU_READY_DELAY = 3.0

local function IsGameplaySettled()
    return HasEnteredGameplay
        and (os.clock() - GameplayEnterClock >= WORLD_READY_GRACE)
        and IsInGameplayWorld()
        and not IsWorldTearingDown(GetCurrentWorld())
end

local function GetCachedMainMenu()
    if IsObjValid(CachedMenuWidget) then
        return CachedMenuWidget
    end
    CachedMenuWidget = nil
    MenuFirstSeenClock = nil
    local now = os.clock()
    if now - LastMenuScanClock < 2.0 then
        return nil
    end
    LastMenuScanClock = now
    local menus = nil
    pcall(function() menus = FindAllOf("MainMenuOverviewWidgetBP_C") end)
    if menus and #menus > 0 and IsObjValid(menus[1]) then
        CachedMenuWidget = menus[1]
        MenuFirstSeenClock = now
    end
    return CachedMenuWidget
end

local function TryTriggerLevelLoad(menu)
    if IsInGameplayWorld() then
        if not HasEnteredGameplay then
            HasEnteredGameplay = true
            GameplayEnterClock = os.clock()
            LevelLoadInProgress = false
            ShouldAutoLoadLevel = false
            Log("[CO-OP] *** SUCCESSFULLY INSIDE STATION GAMEPLAY (DemoMapka)! ***")
        end
        return true
    end

    if not ShouldAutoLoadLevel or LevelLoadExhausted then
        return false
    end

    local World = GetCurrentWorld()
    if IsWorldTearingDown(World) or not CachedWorldIsMenu then
        return false
    end

    local now = os.time()
    -- The station map takes a while to stream in; don't click again mid-load
    if LevelLoadInProgress and (now - LevelLoadStartTime < 20) then
        return true
    end

    if not IsObjValid(menu) then
        menu = GetCachedMainMenu()
    end
    -- No main menu = loading screen or intro; wait instead of forcing a level change
    if not IsObjValid(menu) then return false end

    -- Wait for menu widgets to finish Construct / UpdateContinueButton
    if MenuFirstSeenClock and (os.clock() - MenuFirstSeenClock < MENU_READY_DELAY) then
        return false
    end

    LevelAttemptCount = LevelAttemptCount + 1
    LevelLoadInProgress = true
    LevelLoadStartTime = now
    Log(string.format("[CO-OP] Station Level Load Attempt #%d (Role: %s)...", LevelAttemptCount, tostring(Role)))

    local canLoad = false
    pcall(function() canLoad = (menu.bCanBeLoaded == true) end)

    if canLoad then
        Log("[CO-OP] [STAGE 1] Save slot confirmed! Clicking Continue Button...")
        local s = pcall(function()
            if IsObjValid(menu) and menu.BndEvt__ContinueButton_K2Node_ComponentBoundEvent_1_OnClicked__DelegateSignature then
                menu:BndEvt__ContinueButton_K2Node_ComponentBoundEvent_1_OnClicked__DelegateSignature()
            end
        end)
        LevelLoadExhausted = true
        ShouldAutoLoadLevel = false
        return s
    end

    if Role == "host" then
        pcall(function()
            if IsObjValid(menu) and IsObjValid(menu.MapSelectionWidget) then
                local buttons = menu.MapSelectionWidget.MapsButtons
                if buttons and #buttons > 0 and IsObjValid(buttons[1]) then
                    pcall(function() buttons[1]:GamePadClick() end)
                    pcall(function() buttons[1]:BndEvt__WBP_MapSelectionButton_Button_22_K2Node_ComponentBoundEvent_0_OnButtonClickedEvent__DelegateSignature() end)
                end
            end
        end)
        if IsObjValid(menu) then
            Log("[CO-OP] [STAGE 2] No save to continue, starting a New Game...")
            pcall(function() menu:StartNewGame() end)
        end
    else
        Log("[CO-OP] [STAGE 2] Guest has no save to continue; click New Game on the menu to join.")
    end

    LevelLoadExhausted = true
    ShouldAutoLoadLevel = false
    return false
end

-- Role Actions
local function ExecuteHostGame(menu)
    Log("[CO-OP] >>> OPTION 1: HOST A WORLD <<<")
    LockAndSetRole("host")
    ShouldAutoLoadLevel = true
    LevelAttemptCount = 0
    LevelLoadInProgress = false
    LevelLoadExhausted = false
    StartHostRelay()
    TryTriggerLevelLoad(menu)
end

local function ExecuteJoinGame(menu, promptForIP)
    Log("[CO-OP] >>> OPTION 2: JOIN A WORLD <<<")
    local targetIP = "127.0.0.1"

    if promptForIP then
        -- Open dialog asynchronously (NO /wait so game thread never hangs)
        os.execute('start "" /b pythonw "coop_menu.py"')
    end

    local f = io.open("net/host_ip.txt", "r") or io.open("host_ip.txt", "r")
    if f then
        local content = f:read("*all")
        f:close()
        if content and content:match("%d+%.%d+%.%d+%.%d+") then
            targetIP = content:match("%d+%.%d+%.%d+%.%d+")
        end
    end

    Log(string.format("[CO-OP] Connecting to Host at %s:7777...", targetIP))
    LockAndSetRole("guest")
    ShouldAutoLoadLevel = true
    LevelAttemptCount = 0
    LevelLoadInProgress = false
    LevelLoadExhausted = false
    StartGuestRelay(targetIP)
    TryTriggerLevelLoad(menu)
end

-- Hook Main Menu DLC Button Click
pcall(function()
    RegisterHook("/Game/Blueprints/Widgets/MainMenu/MainMenuOverviewWidgetBP.MainMenuOverviewWidgetBP_C:BndEvt__MainMenuOverviewWidgetBP_DLCButton_K2Node_ComponentBoundEvent_3_OnClicked__DelegateSignature", function(self)
        SafeExec(function()
            local menu = nil
            pcall(function() menu = self:get() end)
            if (Role == "host" or Role == "guest") and IsObjValid(menu) then
                local canLoad = false
                pcall(function() canLoad = (menu.bCanBeLoaded == true) end)
                if IsObjValid(menu.ContinueButton) and canLoad then
                    pcall(function() menu:BndEvt__ContinueButton_K2Node_ComponentBoundEvent_1_OnClicked__DelegateSignature() end)
                else
                    pcall(function() menu:StartNewGame() end)
                end
                return
            end

            Log("[CO-OP] DLC clicked! Opening Host / Join Selector Dialog...")
            -- Launch asynchronously without /wait
            os.execute('start "" /b pythonw "coop_menu.py"')
        end)
    end)
end)

-- ============================================================
-- Pause Menu & ESC Glitch Fix
-- ============================================================
local function RestoreGameplayInput()
    local pc = GetLocalController()
    if pc then
        pcall(function()
            pc.bShowMouseCursor = false
            pc.bEnableClickEvents = true
            pc.bEnableMouseOverEvents = true
            pc:SetIgnoreLookInput(false)
            pc:SetIgnoreMoveInput(false)
        end)
        local WBP = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
        if WBP and WBP:IsValid() then
            pcall(function()
                WBP:SetInputMode_GameOnly(pc)
                WBP:SetFocusToGameViewport()
            end)
        end
        local player = GetLocalPlayer()
        if player and player:IsValid() then
            pcall(function()
                if player.SetDefaultWidgetInteraction then
                    player:SetDefaultWidgetInteraction()
                end
            end)
        end
    end
end

pcall(function()
    RegisterHook("/MenuSystemPro/Blueprints/UI/Menus/Ingame/IngameMenuContainerWidgetBP.IngameMenuContainerWidgetBP_C:ResumeGame", function(self)
        local container = nil
        pcall(function() container = self:get() end)
        if IsObjValid(container) then
            pcall(function() container:RemoveFromViewport() end)
            pcall(function() container:SetVisibility(2) end)
        end
        RestoreGameplayInput()
    end)
end)

pcall(function()
    RegisterHook("/MenuSystemPro/Blueprints/UI/Menus/Ingame/IngameMenuOverviewWidgetBP.IngameMenuOverviewWidgetBP_C:BndEvt__ResumeButton_K2Node_ComponentBoundEvent_1_OnClicked__DelegateSignature", function(self)
        local overview = nil
        pcall(function() overview = self:get() end)
        if IsObjValid(overview) then
            if IsObjValid(overview.IngameMenuWidget) then
                pcall(function() overview.IngameMenuWidget:RemoveFromViewport() end)
                pcall(function() overview.IngameMenuWidget:SetVisibility(2) end)
            end
            pcall(function() overview:RemoveFromViewport() end)
            pcall(function() overview:SetVisibility(2) end)
        end
        RestoreGameplayInput()
    end)
end)

pcall(function()
    RegisterHook("/MenuSystemPro/Blueprints/UI/Menus/Ingame/IngameMenuOverviewWidgetBP.IngameMenuOverviewWidgetBP_C:OnPressedBack", function(self)
        local overview = nil
        pcall(function() overview = self:get() end)
        if IsObjValid(overview) then
            if IsObjValid(overview.IngameMenuWidget) then
                pcall(function() overview.IngameMenuWidget:RemoveFromViewport() end)
                pcall(function() overview.IngameMenuWidget:SetVisibility(2) end)
            end
            pcall(function() overview:RemoveFromViewport() end)
            pcall(function() overview:SetVisibility(2) end)
        end
        RestoreGameplayInput()
    end)
end)

-- Dedicated Hotkeys
RegisterKeyBind(Key.F9, function()
    SafeExec(function()
        ExecuteHostGame(GetCachedMainMenu())
    end)
end)

RegisterKeyBind(Key.F8, function()
    SafeExec(function()
        ExecuteJoinGame(GetCachedMainMenu(), true)
    end)
end)

RegisterKeyBind(Key.F7, function()
    SafeExec(function()
        if not IsInGameplayWorld() then return end
        local f = io.open("net/remote_player.state", "r")
        if not f then return end
        local line = f:read("*line")
        f:close()
        if not line or line == "" then return end
        local x, y, z = line:match("([%d.-]+)%s+([%d.-]+)%s+([%d.-]+)")
        if not x then return end
        local player = GetLocalPlayer()
        if IsActorAlive(player) then
            local targetLoc = {X = tonumber(x) + 100.0, Y = tonumber(y) + 100.0, Z = tonumber(z) + 10.0}
            pcall(function() player:K2_SetActorLocation(targetLoc, false, {}, false) end)
            Log(string.format("[CO-OP] Teleported to partner at (%.1f, %.1f, %.1f)", targetLoc.X, targetLoc.Y, targetLoc.Z))
        end
    end)
end)

-- Guest: F next to a host proxy (trash, vehicle, customer) interacts with it in the host's world
local LastGuestActionTime = 0
local LastGuestActionEntity = nil
RegisterKeyBind(Key.F, function()
    if Role ~= "guest" then return end
    SafeExec(function()
        local player = GetLocalPlayer()
        if not player then return end
        local pl = player:K2_GetActorLocation()
        local best, bestD, bestKind = nil, 300.0 * 300.0, nil
        for id, p in pairs(Proxies) do
            if p.cur then
                local dx, dy, dz = p.cur.X - pl.X, p.cur.Y - pl.Y, p.cur.Z - pl.Z
                local d = dx * dx + dy * dy + dz * dz
                if d < bestD then
                    best, bestD, bestKind = id, d, p.kind
                end
            end
        end
        if best then
            local now = os.time()
            if best == LastGuestActionEntity and (now - LastGuestActionTime < 1) then
                return
            end
            LastGuestActionTime = now
            LastGuestActionEntity = best

            if bestKind == "trash" then
                SendEvent("GUEST_TRASH " .. best)
                SendEvent("GUEST_ACT " .. best .. " trash")
                DestroyProxy(Proxies[best])
                Proxies[best] = nil
            elseif bestKind == "car" then
                SendEvent("GUEST_ACT " .. best .. " fuel")
            elseif bestKind == "npc" then
                SendEvent("GUEST_ACT " .. best .. " checkout")
            end
        end
    end)
end)

-- Loops
-- 20 Hz visual smoothing (only while connected & inside gameplay); reads/writes IPC at 10 Hz
local FastTick = 0
LoopAsync(50, function()
    if (Role ~= "host" and Role ~= "guest") or not CheckPeerStatus() then
        return false
    end
    FastTick = FastTick + 1
    SafeExec(function()
        if not IsGameplaySettled() then return end
        if FastTick % 2 == 0 then
            SyncLocalPlayerState()
            ReadRemotePuppetTarget()
            ProcessIncomingEvents()
        end
        InterpolateRemotePuppet()
        if Role == "guest" then DriveProxies() end
    end)
    return false
end)

-- Host, 4 Hz: stream customer/car/trash transforms (only while a partner is listening)
LoopAsync(250, function()
    if Role ~= "host" or not CheckPeerStatus() then
        return false
    end
    SafeExec(function()
        if IsGameplaySettled() then HostSendTransforms(false) end
    end)
    return false
end)

-- Every UObject access happens on the game thread. Touching UObjects from the LoopAsync thread
-- during a level transition hung that thread and silently killed all sync (host log stopped dead).
local SlowTick = 0
LoopAsync(1000, function()
    SlowTick = SlowTick + 1
    if not HasEnteredGameplay and SlowTick % 3 == 0 then
        ReadLocalProfile()
    end
    EnsureBackgroundRelay()

    -- Skip queuing onto game thread every second when solo inside gameplay
    if HasEnteredGameplay and Role ~= "host" and Role ~= "guest" and SlowTick % 3 ~= 0 then
        return false
    end

    SafeExec(function()
        UpdateInGameHUD()

        if IsInGameplayWorld() then
            if not HasEnteredGameplay then
                HasEnteredGameplay = true
                GameplayEnterClock = os.clock()
                LevelLoadInProgress = false
                ShouldAutoLoadLevel = false
                RestoreGameplayInput()
                ResetQuestTracking()
                Log("[CO-OP] *** CONNECTED TO GAS STATION WORLD! MULTIPLAYER SYNC RUNNING. ***")
            end

            -- Wait for level BeginPlay & streaming to finish before syncing/destroying actors
            if not IsGameplaySettled() then
                return
            end

            local peerConnected = CheckPeerStatus()
            if peerConnected then
                SyncEconomyLoop()
                SyncTimeLoop()
                SyncQuestLoop()
                if SlowTick % 3 == 0 then ResendRecentObjectives() end
            end

            if Role == "host" and peerConnected then
                if SlowTick % 2 == 0 then HostScanEntities() end
                if SlowTick % 6 == 0 then HostSendRoster() end
                if SlowTick % 30 == 0 then Log(string.format("[WORLD] Streaming %d customers/cars/trash to partner", HostEntityCount)) end
            elseif Role == "guest" and SlowTick % 4 == 0 then
                SuppressGuestWorld()
            end
        else
            -- Left gameplay world -> invalidate cached actors
            if HasEnteredGameplay then
                HasEnteredGameplay = false
                GameplayEnterClock = 0.0
                ResetPuppetState()
                InvalidateWorldCaches()
                ResetQuestTracking()
                ClearProxies()
                HostEntities, HostEntityCount = {}, 0
            end
            if (Role == "host" or Role == "guest") and ShouldAutoLoadLevel and not LevelLoadExhausted then
                TryTriggerLevelLoad(nil)
            end
        end
    end)
    return false
end)

Log("GasStationCoop Engine v2.0 initialized. 3D Character Puppets, Floating Name Tags, and State Replication active.")
