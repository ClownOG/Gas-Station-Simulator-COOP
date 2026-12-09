# GasStationCoop (Fixed & Optimized Release)

Plug-and-play co-op multiplayer mod package for **Gas Station Simulator** (UE 4.27), powered by UE4SS and a lightweight Python UDP state relay.

Original mod by **Nithin Kumar (`@Nithinkumaru777`)**. This release includes targeted performance, stability, and VPN networking fixes so both **Host** and **Guest** can play smoothly over LAN, Radmin VPN, ZeroTier, Hamachi, Tailscale, or port-forwarded IP.

---

## What Was Fixed in This Release

1. **Eliminated Game-Thread Stutter & Micro-Freezes (`Mods\GasStationCoop\scripts\main.lua`):**
   - Cached Unreal `UObject` lookups (`PlayerCharacter_BP_C`, `World`, `QuestSubsystem`, `Ultra_Dynamic_Sky_BP_*`, `MainMenuOverviewWidgetBP_C`, and station buildings) with scan cooldowns instead of scanning `GUObjectArray` every tick.
   - Gated background sync timers (`LoopAsync`) **before** calling `ExecuteInGameThread` when playing solo or waiting with no peer connected.
   - Reduced synchronous disk I/O by only writing `net\local_player.state` when the player moves/rotates (or on heartbeat), batching `net\events.out` writes, and skipping unnecessary `PrintString` / profile polling in gameplay.
   - Removed nested `ExecuteInGameThread` scheduling inside `ProcessIncomingEvents()` and reduced `SuppressGuestWorld()` AI manager scans to safe intervals.
   - Disabled unused global UE4SS engine hooks (`HookInitGameState`, `HookCallFunctionByNameWithArguments`, `HookBeginPlay`, `HookLocalPlayerExec`) in `UE4SS-settings.ini`.
2. **Fixed Infinite `StartNewGame()` / Level-Load Retry Loop:**
   - Gated automatic level loading behind an explicit `net\autoload.flag` trigger (set by `play_coop.py`, `coop_menu.py`, or `F8`/`F9`) and capped retries at 2 attempts so launching the game normally never loops `StartNewGame()` every 20 seconds.
3. **Fixed UDP Relay CPU Spin & Duplicate Processes (`gss_relay.py`):**
   - Replaced the non-blocking `recvfrom()` busy-wait loop with `select.select` and disabled Windows UDP `SIO_UDP_CONNRESET` (`WinError 10054`) ICMP errors so idle/disconnected relays use ~0% CPU.
   - Replaced the optional `psutil` dependency with native Win32 API process cleanup for `relay.pid`, removed `SO_REUSEADDR` on host UDP bind to prevent duplicate listeners on port `7777`, and ensured sockets close cleanly on exit.
   - Throttled `peer.state` and `remote_player.state` disk writes.
4. **Automatic VPN Adapter Priority (`gss_relay.py`, `play_coop.py`, `coop_menu.py`):**
   - Dynamically detects virtual VPN adapters (**Radmin VPN `26.x.x.x`**, **Hamachi `25.x.x.x`**, **Tailscale `100.64–127.x.x`**, **ZeroTier**, and WireGuard/VPN interfaces) ahead of your local LAN IP (`192.168.x.x` / `10.x.x.x`)—so clicking **Host** automatically copies the correct shareable VPN IP with zero hardcoded addresses.
5. **Display & Graphics Stability:**
   - Configured UE4SS to use `GraphicsAPI = dx11` with `GuiConsoleEnabled = 0` and removed forced `-borderless` launch flags from `play_coop.py` so your `GameUserSettings.ini` windowed/resolution preferences are respected without black-screen issues.
6. **GOG Storefront Auto-Detection & Save-Overwrite Protection (`play_coop.py`):**
   - Automatically detects GOG builds (`goggame-*.info`) and launches with `-Storefront=GOGOnlineSubsystem` via `GSS2.exe`.
   - Stopped `ensure_starter_saves()` from overwriting existing saves in `%LOCALAPPDATA%\GSS2\Saved\SaveGames\` on every launch, and skips copying RV-Camp-dependent starter saves when `DLC008_RVCamp.pak` is not installed (preventing `"Cannot load DLC save without DLC!"` errors).
7. **Fixed `UE4SS` `EXCEPTION_ACCESS_VIOLATION` Co-op Crashes (`Mods\GasStationCoop\scripts\main.lua`):**
   - Added `IsObjValid`, `IsActorAlive`, and `IsWorldTearingDown` checks before every cached `UObject` / `UActorComponent` call (`HostSendTransforms`, `DriveProxies`, `SyncTimeLoop`, `SuppressGuestWorld`, `SpawnRemotePuppet`, and UI hooks) so GC'd or destroyed actors never cause C++ access violations.
   - Added a 6-second level-entry grace period (`WORLD_READY_GRACE`) before running `SuppressGuestWorld()` or entity/puppet replication, preventing actor destruction during Unreal `BeginPlay` and level streaming.
   - Added a 3-second menu-ready delay in `TryTriggerLevelLoad()` and stopped Guest auto-load from racing `StartNewGame()` when no save exists.
8. **Smooth Co-Op Puppets, Animations & Name Tags (`Mods\GasStationCoop\scripts\main.lua`, `gss_relay.py`):**
   - Replaced the first-person torso-only `worker` mesh (`Player_Modular_Base_01`) with a verified full-body worker mesh (`SK_GasolineDelivery_B`) so no character renders headless or legless.
   - Kept puppet/NPC skeletal mesh component ticking and visibility enabled (`VisibilityBasedAnimTickOption = 0`, `SetAnimationMode(1)`, `Play(true)`, `bHiddenInGame = false`, `SetVisibility(true, true)`) so puppets no longer freeze in an A-pose or T-pose.
   - Added 20 Hz (`50 ms`) client/puppet position & rotation interpolation with velocity-based Walk/Idle animation transitions and 10 Hz IPC sync, and fixed `gss_relay.py` ignoring its own `GSS_BEACON` broadcasts so the Host never overwrites `client_addr` every 1.5s (plus race-safe `local_player.state` sends).
   - Raised and scaled the floating 3D name tag (`NAMETAG_HEIGHT = 232.0`, `WorldSize = 20.0`) with clean ASCII sanitization so it floats cleanly above the character's head.

---

## Prerequisites

- **Gas Station Simulator** (PC)
- **Python 3.10 or newer** (make sure **"Add Python to PATH"** is checked during installation)
- **Microsoft Edge WebView2 Runtime** (pre-installed on most Windows 10/11 PCs; [download here](https://developer.microsoft.com/en-us/microsoft-edge/webview2/) if missing)
- **For Online Play:** A virtual LAN VPN (**Radmin VPN**, **ZeroTier**, **Hamachi**, or **Tailscale**) **OR** UDP port **`7777`** port-forwarded on the Host's router

> **Important:** **Both** the Host and the Guest must install this patched release for smooth synchronization.

---

## Installation

1. Locate your *Gas Station Simulator* binaries folder:
   ```text
   <GameFolder>\GSS2\Binaries\Win64\
   ```
   *(This is the folder containing `GSS2-Win64-Shipping.exe`.)*
2. Extract the **entire contents** of `GasStationCoop-Fixed-Release.zip` directly into `GSS2\Binaries\Win64\`, overwriting if prompted.
   - After extraction, `dwmapi.dll`, `UE4SS.dll`, `UE4SS-settings.ini`, `play_coop.py`, `gss_relay.py`, `Mods\`, and `net\` should sit right next to `GSS2-Win64-Shipping.exe`.
3. Double-click **`install_requirements.bat`** (or run `python -m pip install -r requirements.txt` inside `GSS2\Binaries\Win64\`).
4. If Windows Defender Firewall prompts you for `GSS2-Win64-Shipping.exe` or `python`/`pythonw`, allow **Private & Public** networks (UDP port `7777`).

---

## How to Host & Join

### Option A: Using the Co-op Launcher (Recommended)
1. **Both players:** Connect to the same VPN room (e.g., Radmin VPN or ZeroTier) or ensure you are on the same LAN.
2. **Host:**
   - Run `python play_coop.py` (from `GSS2\Binaries\Win64\`).
   - Enter your display name, pick a character model, and click **START HOST SERVER & ENTER**.
   - Your VPN/LAN IP is automatically copied to your clipboard—send it to your friend.
   - Load your existing save (recommended) or start a new game.
3. **Guest:**
   - Run `python play_coop.py`.
   - Enter your display name and pick a character model.
   - Either click **Quick Connect** if the Host is auto-discovered on LAN/VPN, or paste the Host's IPv4 address (e.g., Radmin `26.x.x.x`) and click **CONNECT TO STATION & ENTER**.

### Option B: In-Game Hotkeys / Main Menu
- On the Main Menu, click **DLC** to open the Host/Join selector, or press **`F9`** (Host) / **`F8`** (Join).
- In-game, press **`F7`** to teleport to your partner, and Guest can press **`F`** near trash/cars/customers to interact in the Host's world.

---

## Troubleshooting & Recommended Settings

- **Black screen or unclickable taskbar window on launch:**
  - Open `%LOCALAPPDATA%\GSS2\Saved\Config\WindowsNoEditor\GameUserSettings.ini` and set `FullscreenMode=2` (Windowed), `bUseVSync=False`, and `FrameRateLimit=60.000000` (or `75.000000`).
  - You can also launch the executable with `-windowed -ResX=1280 -ResY=720 -nosplash`.
- **Guest cannot connect / stays on "Connecting to Host station...":**
  - Verify both players are in the same Radmin VPN / ZeroTier / Hamachi network and that the Host pasted the VPN IP (`26.x.x.x` / `25.x.x.x`), not a `192.168.x.x` local address (unless playing on the same home Wi-Fi/LAN).
  - Allow inbound **UDP port `7777`** in Windows Firewall on the Host PC.
- **"Cannot load DLC save without DLC!" when clicking Continue or Load:**
  - That message appears if a save slot in `%LOCALAPPDATA%\GSS2\Saved\SaveGames\` (such as bundled starter saves from older co-op packages) was saved with a DLC that is not installed in your `GSS2\Content\Paks\` folder (e.g., `DLC008_RVCamp.pak`).
  - `play_coop.py` automatically detects GOG builds (`-Storefront=GOGOnlineSubsystem`) and refuses to overwrite your existing saves or plant RV-Camp-locked starter saves when that DLC is missing. Start a **New Game** (or remove incompatible third-party `.sav` files from `%LOCALAPPDATA%\GSS2\Saved\SaveGames\`) to create a clean save matching your installed DLCs.
- **Need to play solo without co-op:**
  - Launch `GSS2-Win64-Shipping.exe` normally; with no active co-op session, the mod keeps game-thread hooks idle.
- **Checking mod logs:**
  - Runtime logs are written to `GSS2\Binaries\Win64\UE4SS.log`.

