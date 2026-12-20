# VoyageMP — co-op for The Last Caretaker (prototype)

Two players each run their own copy of the game with the same save. VoyageMP shows the other player
as an animated character and keeps the world in sync. Connections go through Steam's relay network by
default, so neither player sees the other's IP address.

**What syncs**

* The other player, as an animated character wearing their equipped parts.
* Doors and switches (including lights and power switches).
* Time of day, weather and the sea: the joining player's world follows the host's, so boats ride the same waves.
* Vehicles (the boat, the gyrocopter and the jet ski): whoever drives moves it for both players, and you see
  each other on board. A vehicle placed during the session appears for the other player too.
  Fuel, battery charge and damage are shared, including batteries, tanks and machines fixed to the vehicle.
* Fuel, water and gas in tanks and canisters that stand on land are shared too, such as the methane that feeds the
  boilers and heaters of the frozen area.
* Ice: what one player melts or breaks is melted or broken for both. Each player gets the loot of their own world.
* Cables: one you plug in at both ends appears for the other player, and unplugging either end removes it for them.
* Enemies: both players see the same ones in the same places, and share damage and kills. An enemy goes for whoever
  is closer or hit it last. Swarms move separately for each player; only kills are shared.
* Elevators: a ride started or stopped by one player runs for the other too.
* Machines being turned on, put on standby or turned off.
* Items on the ground: when one player drops items, they appear for the other; when one player picks up
  a pile, it disappears for the other.
* Building: when a player builds a machine or decoration from the build menu, or places a machine or a
  storage box by dropping its item, it appears for the other player. Moving it, welding it to the world or to another machine, unwelding it and removing it are
  synced too, and a new storage box's contents are shared like any other box.
* Storage boxes: what's in them is the same for both players. Putting items in, taking them out, and
  crafting (which uses materials from boxes nearby) all update the box for the other player too. Your own
  inventory stays your own.
* Items with their own data (weapons, tools, equipment, seeds...): when one player takes such an item out
  of a box that came with the save, it disappears from the other player's box too, so it can't be taken
  twice. The item's data itself is never sent.
* Crafting machines (fabricators, the food processor): what one player crafts comes out once, for both
  players. A recipe that was still queued in the save is finished by the host's machine only.
* Recyclers and composters: only the host's machine does the work. Whatever the joining player puts or
  throws into one is handed to the host's machine, and the piles it throws out appear once for both
  players. Items left inside these machines from the save are the host's: the joining player's copy of
  them is cleared when they first connect.
* Fishing nets: only the host's net catches materials. Its catch container holds the same items for both
  players, and taking something out of it updates it for the other player too. (While connected, the
  joining player's own net doesn't catch, so nothing is caught twice.)
* Catch-up: when the joining player connects (or reconnects), they receive the host's current door and
  switch and machine states (the host's world wins), and both players receive the machines the other
  built earlier in this session, welded or loose as they were, and the host's box contents.

**Status: early prototype.** Not synced yet: machines already in the save (each player's stay as they are),
crafting progress (only the player who queued a recipe sees it being made; the finished item comes out for
both), items with their own data that a player puts INTO a box (only that player's copy of the box has
them, since recreating them would mean sending the item's data), items with their own data put into a
recycler by the joining player (their own recycler processes those, and only they see the result), cables with a
loose end, and player inventories. Weather is made around the host, so a joining player
many kilometres away may see calmer weather than the host does. After a player
restarts their game,
machines built before the restart are no longer kept in sync. Each player keeps their own
inventory. Both players should start from copies of the same save.

Read [SECURITY.md](SECURITY.md) before playing: it explains what you share with the other player.

## Requirements

* Windows 10 or 11 and The Last Caretaker on Steam, with Steam running.
* Nothing else: the launcher uses only what comes with Windows, and VoyageMP brings the exact UE4SS build it is
  tested with.

## Install

1. Unzip VoyageMP anywhere (for example your Desktop).
2. Double-click **Launch VoyageMP.cmd**. The launcher finds the game through Steam (or click *Change...* and pick
   The Last Caretaker's folder).
3. Click **Install**. If you have no UE4SS yet, VoyageMP installs its bundled UE4SS with the debug console and
   hot reload turned off, and only VoyageMP enabled. If you already use UE4SS with other mods, only VoyageMP is
   added; your UE4SS, its settings and your other mods are left alone. **Remove** undoes exactly what was
   installed.

## Updates

When it opens, the launcher asks GitHub whether there is a newer version (untick *Check for updates* to turn that
off). If there is, click **Update**: it downloads it, checks that it is genuine, installs it and restarts. Close the
game first. Nothing is ever installed without your click, and **Back to ...** returns to the version you had.

Both players need the same version: the launcher says so and won't connect otherwise.

## Play

**Host**

1. In the launcher, pick *I'm hosting*, choose the save you want to play together, and click **Start hosting**.
   A session code is copied to your clipboard (it is never shown on screen, so it's safe while streaming).
2. Send the code **privately** to the one friend you invite.
3. Click **Start game** and load that save.

**Joining player**

1. Pick *I'm joining*, paste the code from your host and click **Join**.
2. If you don't have the host's save yet, the launcher offers it: click **Accept the host's save**. It is copied
   over the encrypted connection, checked, and put into the same save slot; your own saves are backed up to
   `Documents\VoyageMP\SaveBackups` first. (If the game is open, it waits until you close it.)
3. Click **Start game** and load that save.

No port forwarding is needed, and neither of you sees the other's IP address: everything goes through Steam's
relay network. Click **Stop** (or close the launcher) to stop sharing; a new code is made every time you host.

**Testing together:** click **Test checklist** for a step-by-step list that matches your version. It opens in your
browser from your own PC, loads nothing from the internet, and your answers stay in that browser.

**If something goes wrong:** click **Collect my logs** (saved to `Documents\VoyageMP\MyLogs`) or, while connected,
**Send my logs to the other player** (they land in the host's `Documents\VoyageMP\ReceivedLogs` after they accept).
SteamIDs, IP addresses, session codes and your Windows user name are removed from the logs first.
You don't need to be connected to collect them, even after the game or launcher has closed: the launcher keeps
its own log and a copy of the last few game logs in `Documents\VoyageMP\Logs` (newest 10 launcher runs and 5 game
sessions), and includes them. Send them later by connecting with your friend's code and clicking **Send**.

## Troubleshooting

* **"Mods detected" when the game starts (game update 8.0 or later).** The game shows this whenever a mod loader is
  installed, and waits (black window) until you answer. Select **OK** to play with VoyageMP. Both players need the same
  VoyageMP version, one made for the current game update.
* **The game closes about 10 seconds after starting (game update 6.0 or later), with or without mods.**
  On PCs with Windows Smart App Control turned on, Windows blocks the game's new built-in web browser helper
  (`EpicWebHelper.exe`) and the game shuts down when the helper can't start. This is not caused by
  VoyageMP. Adding `-nocef` to the game's launch options in Steam (right-click the game, Properties,
  Launch Options), or ticking *-nocef* in the launcher, turns that browser off so the game can run; any in-game
  pages that use it won't open. Tested with VoyageMP on update 6.0.
* **Windows says it blocked the game (error 0x11c7, "Application Control policy").** Since update 6.0 the game's
  files are signed in a way some Windows installs don't trust yet, and Smart App Control may block the game
  itself, with or without mods. This is between the game and Windows; Windows Update or a game update fixes it.
* **"Windows protected your PC" when opening the launcher.** Files from a downloaded zip are marked as coming
  from the internet. Right-click the zip, Properties, tick *Unblock*, then unzip again.