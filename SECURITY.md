# VoyageMP security model

VoyageMP connects two copies of The Last Caretaker over the internet. This file explains what is
protected, what is not, and what you share with the person you play with.

## Connection modes

| Mode | How | Your IP address | Flood protection |
|---|---|---|---|
| **Steam relay (default)** | Valve's Steam Datagram Relay network | **Hidden** from the other player | Absorbed by Steam's relays |
| Direct UDP (developer testing only, not in the launcher) | Straight between the two PCs | **Visible** to the other player | None beyond dropping bad packets |

In Steam relay mode VoyageMP **disables direct peer-to-peer connections (ICE)** and checks, before it does
anything else, that the setting really is off (it verifies the setting by name and reads it back). If that
check fails, the relay refuses to start instead of silently falling back to a direct connection.

The relay is built into the launcher. It uses the game's own `steam_api64.dll` from your game install
(VoyageMP does not ship it) and refuses to load it unless it lies inside the game folder and carries a valid
digital signature.

## Who can connect

The host gets a new random **session code** every time they start hosting. Only someone with that code can
join, and the host locks onto the first player who proves they have it.

* Share the code **privately** (direct message, voice) — never in a public channel or on stream.
* The launcher copies the code to your clipboard and never shows it on screen (safe while streaming), and
  clears it from the clipboard once your friend has joined. The joining player's code box hides what is typed.
* A code is only valid for that hosting session. Restarting the host makes a new one.

## What the network protects

* **Encryption and integrity.** Every message is encrypted and authenticated with keys derived from the
  session code (HKDF-SHA256, HMAC-SHA256 keystream, HMAC-SHA256 tag), on top of Steam's own encryption.
* **No strangers.** Unauthenticated messages are dropped silently and nothing is ever sent back to them.
* **No replays.** Each message carries a strictly increasing counter; old messages are rejected.
* **Size and rate limits** on everything received.
* **Delivery receipts.** Each game tells the other the number of the last message it read. A false receipt can only
  make the sender skip or repeat its own updates; numbers that were never sent are ignored.
* **Quiet logs.** The relay's output never contains IP addresses, SteamIDs or the session code. Steam's DLL
  normally prints your SteamID to the console; VoyageMP suppresses all of the DLL's console output.

## What the game side protects

Even the person you invite is treated as untrusted input:

* Positions, angles and animation values must be finite numbers within sane bounds.
* Character part meshes must be `/Game/Characters/...` skeletal meshes; nothing else is loaded.
* Door, switch and machine on/off updates are strictly parsed, range-checked and applied only through the
  game's own setters. Counts and sizes are capped. The other player's character is rebuilt at most once every 2 s.
* Item drops: only game item assets (`/Game/Data/Assets/.../DA_*`, verified to be real items) can appear,
  at most 50 per pile, and only within 20 m of the other player's own position. Remote drops are created
  through the game's own drop code at a limited rate, from an empty scratch inventory that is checked
  afterwards, so nothing is ever added to your inventory.
* Item pickups: a remote pickup only removes a pile if it is within reach of the other player and, for
  piles from the save, holds the same item at the same spot. Piles are never matched on their id alone.
* Only real pickups and drops are sent: your own inventory must change at the same moment, so items
  that despawn by themselves are never reported.
* Time, weather and waves: only the host's are followed, every value is range-checked, at most 8 weather areas
  are accepted, and weather types must be ones your own game uses. Either player's game clock (which the waves
  run on) can only be moved forward, at most every 2 seconds and never past a fixed limit.
* Vehicles: the other player can move any vehicle in your world, and you along with it if you are standing on it.
  Positions and speeds are range-checked, at most 4 vehicles are accepted per message, and a vehicle you are
  driving can't be removed. The only other effect is taking off a mooring line that they also had and took off.
  A vehicle is never moved to the middle of the map (where the game puts away what it unloads, and where
  everything built on it would then be stored), nor while it is loading or unloading in your world.
* Fuel, charge and damage: the other player can change these on vehicles and what is fixed to them. Amounts stay
  within what your own machine holds, and health never goes below 1, so nothing can be destroyed this way.
  The fuel, water and gas in tanks standing on land can be changed the same way (not their health). Amounts for
  tanks you don't have loaded are remembered for at most 96 of them, for an hour.
* Ice: the other player can melt or break the ice of the frozen area in your world, which can also open the doors it
  blocks. It never grows back.
* Which machine is meant: ids the game makes up differ between two worlds, so machine, switch, cable and tank
  messages also say what kind of machine it is and where, and only a machine of that kind at that place is changed.
* Cables: the other player can unplug any of your cables, and plug cables only between free, fitting sockets of
  machines near them (anywhere for the first minute after connecting). Only the game's own cable types are accepted,
  a limited number per session.
* Enemies: the other player can move, hurt, kill or remove enemies in your world, and make new ones near you (only
  the game's own enemy types, within 250 m of you, one a second, at most 24 at a time). These can attack you, but
  VoyageMP never changes your health: only what happens in your own game does.
* Elevators: only existing elevators can be sent to one of their own floors or stopped.
* Building: only module items (`/Game/Data/Assets/Modules/DA_Item_Module_*` and nine named heating machines, verified to be real items)
  and the three storage-box items can be placed, only within 30 m of the other player, a limited number at a
  time. The other player can
  only move, weld or remove machines that were built during this session — machines that were already
  in your save can never be moved or removed through VoyageMP.
* Building catch-up: right after the other player (re)connects, they may send the machines they built
  earlier in the session. These may be up to 1 km from them, are created one at a time, are skipped if a
  machine already stands at that spot, and the other player can make your game create at most 1024
  machines per game run in total.
* Storage boxes: only player boxes (from the save or built this session), floating supply containers,
  jet-ski boxes and fishing-net catch containers can change, only through the game's own add/remove
  functions, and only plain game items
  (`/Game/Data/Assets/.../DA_*`, verified to be real items). A change must name the box's id, type and
  position (all three must match) and at most 9999 of one item; the number of item changes per second is
  limited. A change from the joining player must be within 100 m of them (the host refuses it otherwise
  and sends its own contents back); the host's world is in charge, so its changes and complete contents
  are accepted up to 2 km away. Your own inventory is never touched. Only the host can send a box's
  complete contents.
* Recyclers and composters: the joining player can hand the host's recycler or composter items to
  process (same item, count and rate limits as boxes; the machine's id, type and position must match and
  it must be within 100 m of them). Only the input can be fed, never the output.
* Machine output: piles a recycler, composter, fabricator or food processor throws out are announced like
  drops, and accepted only right next to your own copy of such a machine (same item and count limits as
  drops).
* Items with their own data (weapons, tools, equipment): their data is never sent or accepted — it is the
  engine's serialized object state, and VoyageMP never feeds bytes from the other player into the game.
  The other player can only ask you to remove one specific such item from a shared box, named by its
  fingerprint (a timestamp and two sizes); nothing is ever created from it.

## What you share with the other player

* **Steam mode:** the session code contains the host's **SteamID** (needed so Steam can route to the host),
  so the invited player learns it. A SteamID identifies a public Steam profile; it does not reveal your IP
  address or location. The host likewise learns the joining player's SteamID from Steam.
* **Direct UDP mode:** your **IP address**.
* Your character's position, facing, animation state and which body-part meshes you are wearing.
* The state of doors and switches you change, the items you drop or pick up, and the machines you build.
  The other player can open/close doors, flip switches, drop items and place machines near themselves,
  pick up piles, put items into and take items out of storage boxes, feed your recyclers and composters,
  and move or remove machines built
  during the session in your world — that is the
  point of co-op — so only invite people you are happy to let do that.

VoyageMP never sends the other player your account name, file paths or any other personal data. Two things are sent only when
you click for them:

* **Your save, if you are hosting** and your friend accepts it: the save file you picked (it may include your
  in-game progress and the game's own record of your SteamID). Only its contents and slot number are sent,
  never its file name.
* **Your logs**, if you click *Send my logs*: SteamIDs, IP addresses, session codes, e-mail addresses and your
  Windows user name are removed from them first, on your PC. *Collect my logs* only saves them for you.

## Receiving a save or logs

* Nothing is received without you clicking **Accept**.
* **A save from the host** must be a real Unreal save file, at most 64 MB, and match the fingerprint offered
  before the transfer. It goes into the same slot number (0-7) under **your own** save name; nothing the other
  side sends is used as a file path. The game must be closed, and all your saves are zipped to
  `Documents\VoyageMP\SaveBackups` first (the newest 20 backups are kept). Like any save from someone else,
  only accept one from a person you trust.
* **Logs from the other player** must be a zip of at most 8 MB that matches its fingerprint; it is stored in
  `Documents\VoyageMP\ReceivedLogs` under a name your launcher picks, and never opened or run.
* **Your own logs** stay on your PC in `Documents\VoyageMP\Logs` (newest 10 launcher runs and 5 game sessions;
  older ones are deleted). They are unscrubbed there, like the game's own log. They leave your PC only when you
  click **Send my logs**, and SteamIDs, IP addresses, session codes, your user name and profile path are removed
  from the copy that is sent or collected.

## What gets installed

* The launcher is a PowerShell script plus C# source that Windows compiles in memory when you start it: there
  is no program file from us for you to trust, and nothing is installed outside the game folder.
* **Install** checks every file against a SHA-256 list before copying. If you have no UE4SS, it installs the
  unmodified UE4SS build VoyageMP is tested with (see THIRD-PARTY-NOTICES.txt for its hashes) with the debug
  console, debug GUI, hot reload and crash memory dumps turned off, and only VoyageMP enabled. If you already
  use UE4SS, only the VoyageMP mod folder is added. **Remove** deletes exactly what Install placed.

## Updates

* The launcher checks for updates on GitHub over https when it opens, unless you turn that off. GitHub sees your IP
  address, as any website does; nothing about you, your game or the other player is sent.
* Every release is signed with the author's key, which is not kept on GitHub. The launcher refuses anything whose
  signature, size or SHA-256 is wrong, and anything that isn't newer than what you have. So someone who got into the
  GitHub page could stop updates, but not send you their own.
* This protects updates, not your first download: check that one's SHA-256 as described below.
* The other player's launcher can tell yours its version number, and nothing else, until both are the same.

## Things to know

* **Steam shows you as playing** The Last Caretaker while the relay runs (it uses the game's Steam app ID).
* **Crash reports.** The game, and Steam's own DLL, may send crash reports to their developers; that is
  their normal behaviour, not something VoyageMP adds.
* **Your save.** The game marks saves made while UE4SS is installed (`bPlayedWithUE4SS`). Back up first.
* **Get VoyageMP only from the person who made it**, and check the zip's SHA-256 against the one they published.
* **Direct UDP mode** is only used by the developer's own tests on one PC.

## Reporting a problem

If you find a security issue, report it privately to the mod author rather than posting details publicly.
