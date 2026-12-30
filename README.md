[README.md](https://github.com/user-attachments/files/36937807/README.md)
![PoppyCoop - Poppy Playtime Multiplayer Mod](banner.jpeg)

# PoppyCoop - Poppy Playtime Multiplayer Mod (Online Co-op)

**Play Poppy Playtime with your friends!** PoppyCoop is a free online multiplayer mod for Poppy Playtime
Chapters 1, 2 and 3 on PC, plus Chapter 5 in beta. No account needed. You just need the launcher.

### [⬇️ Download the latest version](https://github.com/LuJoCoding/Poppy-Coop-Launcher/releases/latest)

> Fan-made. Not affiliated with or endorsed by Mob Entertainment.

⭐ **Enjoying the mod? Please give this repo a star**. It's free and helps other players find PoppyCoop!

## Chapters

| Chapter | Status |
| --- | --- |
| **Chapter 1** | ✅ Playable |
| **Chapter 2** | ✅ Playable |
| **Chapter 3** | ✅ Playable |
| **Chapter 4** | 🧪 Experimental: you see each other, but doors, puzzles and items aren't shared yet |
| **Chapter 5** | 🚧 Beta: story progress is shared, but expect bugs |

## Features

- **See your friends** as full figures with GrabPack, animations and their own colour
- **Shared world:** doors, levers, power, puzzles, items, enemies and checkpoints
- **2, 3 or more players** in one room
- **Teleport** to a friend, **ping** a spot and **chat** in the game
- **Easy launcher:** finds the game, installs the mod and updates itself
- **Windows, Steam Deck and Linux** (with its own AppImage)

## Download

1. Download the launcher zip from the **[latest release](https://github.com/LuJoCoding/Poppy-Coop-Launcher/releases/latest)**
   (not "Source code") and unzip it.
2. Run **`PoppyCoopLauncher.exe`**.

Windows may show "Windows protected your PC" because the launcher isn't signed:
click **More info → Run anyway**.

### Steam Deck and Linux

PoppyCoop officially supports Steam Deck and Linux with its own AppImage. You need Steam with Proton installed.

1. On Steam Deck, switch to **Desktop Mode**.
2. Download **`PoppyCoop_Launcher.AppImage`** from the **[latest release](https://github.com/LuJoCoding/Poppy-Coop-Launcher/releases/latest)**.
3. Right-click it → **Properties** → allow executing (or `chmod +x`).
4. Double-click it. It runs the launcher through Proton by itself.

### Your game

You need to own the chapters you want to play. Steam versions are found automatically. With other versions,
such as Epic Games, you pick the game folder yourself.

## How to play

1. Start the launcher and **click the chapter** you want to play. Only then it sets that chapter up - you
   don't need Chapter 1 to play Chapter 2.
2. The launcher finds the game by itself (Steam libraries, and Steam's download folder where a version
   downgraded with the Steam console always lands). If it can't find it, it says so and you pick the folder.
3. Enter your name, pick a colour and press **Install co-op mod**.
4. One player presses **Create Game** and sends the room code (or the invite). The others press **Join Game**
   and paste it. Or everyone uses **Quick Play** for the public lobby.
5. Press **PLAY**. In the game everyone loads the **same checkpoint** (Play → Load Game).
6. If Windows Firewall asks about `PoppyCoopNet.exe`, click **Allow**.

Everyone needs the **same launcher version**, or the mods won't match. Older installs are updated
automatically when you press PLAY.

### Settings

- **Chapter settings** (button at the top right of a chapter): change the keys (click, then press the new key)
  and switch what is shared - doors & puzzles, picked-up items, inventory, GrabPack hands, pullable objects,
  loaded areas, minigames (Chapter 2), on-screen messages. Everyone in a room should use the same switches.
  Reinstall, uninstall, change or open the game folder here too.
- **Server** (card at the bottom left): the free PoppyCoop relay (default), **Host on this PC**, or your own
  entries (a friend's IP who hosts, or another relay). Every server shows how good the connection is: signal
  bars, ping, jitter and packet loss. Everyone you play with has to pick the same server.
  Hosting needs UDP port 27777 forwarded in your router and a real public IPv4 address (not DS-Lite).
- **Launcher settings** (bottom left): language (English / Deutsch), theme (Dark / Midnight / Light), accent colour,
  animations on/off. The launcher tells you when a new version is out and can update itself.
- **Experimental chapters** (launcher settings): lets you try Chapter 4. You see each other, but doors, puzzles
  and items are not shared yet, and the game may crash.
- **Several games at once** (launcher settings): for Nucleus Co-op / split screen. With a game running, PLAY
  becomes PLAY ANOTHER and starts another window with its own name and colour in the same room.
  Command line for Nucleus handlers / scripts:
  `PoppyCoopLauncher.exe --play --chapter N [--name X] [--color C] [--room CODE] [--dir "game folder"] [--multi]`
  (errors are written to `%APPDATA%\PoppyCoop\cli_last_error.txt`).

### Keys (default)

| Key | What it does |
| --- | --- |
| **F6** | Teleport to another player (loads their area first, so you don't fall out of the map; with 3+ players each press goes to the next one) |
| **F7** | Buddy figure that follows you (solo testing / clips) |
| **O / P** | Record your movement / replay it as a second player (trailer clips) |
| **T** | Ping: marks the spot you look at for everyone |
| **Y** | Chat menu: 1-8 quick messages, or type a message + Enter (Esc closes). `/help` lists the chat commands (`/tp`, `/stats`, `/report`, `/solid`, `/spectate`, ...) |
| **F11** | Status panel: version, fps, ping, play time, deaths, split times and where your friends are. (F10 is the UE4SS console; `coop_status` there still works.) |

Change them in the launcher (chapter settings) - they apply to every chapter. F8 and F9 are intentionally left free for other mods, F10 opens the console.

## What's shared

**Chapter 1:** player figures - a faceless mannequin with a round head in your colour (walk, run, crouch, jump,
lying down when dead) carrying the real Chapter 1 GrabPack (shown once that player has it); launched hands are
the real game hands with the same angle and grab state (holding on = closed hand) and a black cable; doors
(real swing), buttons, power, code and hand pads, puzzles, picked-up items, inventory, checkpoints, deaths;
boxes, toy blocks, chairs and other physics props (while moved and where they were left); the pull platforms
in the factory; which parts of the factory are loaded.

**Chapter 2:** full player figures with GrabPack and animations (crouching figures stay on the floor);
launched hands with cable; the green hand (if one player has it, everyone gets it); doors, floor hatches,
levers, crane handles, vents, spider webs, wooden walls, cut-outs and carts; puzzle pieces (furnace doors,
gears, molds, paint cartridges, garage levers); power, switches, keys, items and checkpoints; **everything the
GrabPack can pull** (barrels, buckets, boxes, bins, ladders, toy blocks, toy boxes, chairs, the train handle...);
**minigames**: Musical Memory - whoever wins, wins for everyone; Whack-a-Wuggy - played together, everyone's
hits add up. Statues is an escape and stays per player.

**Chapter 3:** player figures; doors, levers, power, power poles, hand scanners and puzzles; items, tapes, keys and
GrabPack upgrades; batteries and everything you drag; draggable platforms, toy cars and pressure plates; Miss Delight
and the CatNap chase and fight; story progress and checkpoints.

**Chapter 5 (beta):** player figures; levers, valves, breakers, hand scanners, buttons, doors, power, keys, notes, tapes,
collectibles and story progress. Carried puzzle objects and chases may not be shared yet.

**2, 3 or more players** can share a room. Checkpoints only move forward: a player who is behind can't reset
everyone else's "Load Game" position. Areas a friend is in are loaded for you when you press F6 (or always,
with the switch "Keep friends' areas loaded").

Rooms are public, so the mod only accepts the actions it sends itself from other players (power, switches,
puzzle steps, inventory, item pickups, moving parts with sane values). Anything else is dropped.

## Troubleshooting

- **Can't see anyone:** press F11 (status shows the players), or type `coop_status` in the F10 console.
  - `helper=down`: `PoppyCoopNet.exe` is blocked or was removed by an antivirus. Restore it, allow it, and press PLAY again.
  - Different room: check that the code matches exactly. Copy and paste it instead of typing it.
  - Different chapter or server: everyone must pick the same chapter and the same server in the launcher.
- **Server card shows "No connection":** the free relay has a daily limit. It resets at 01:00 Irish time.

## Credits

- **MushyMeow** started the mod, made the Chapter 5 co-op and hosts the server
- **LuJo** rebuilt the mod and develops it
- **[UE4SS](https://github.com/UE4SS-RE/RE-UE4SS)** by the UE4SS-RE team loads the mod into the game
- Thanks to our testers and everyone on our Discord!

Developed with the help of AI (Claude).

## For developers

- The mod is Lua for UE4SS 3.0.1 (`ue4ss/Mods/PoppyCoop/Scripts`, see `mod-scripts/`). The launcher embeds these
  scripts and installs them.
- The launcher is in `launcher-source/` (C++, Win32 + GDI, built with mingw-w64; see its README). UE4SS, its
  loader and `PoppyCoopNet.exe` are taken from the original launcher 2.0 (`extract_res.py`).
- Developer tools are **off** for players. Turn them on by creating these files in `ue4ss/Mods/PoppyCoop/`:
  - `dev_exec_on.txt`: deep dumps (`dump_now.txt`) and running Lua from `exec_now.txt`.
  - `perf_on.txt`: performance report every 15 s (`perf_<name>.txt`).
  - `trace_on.txt`: log of every hooked call (slow).
  - `crumbs_on.txt`: writes the last block the mod entered to `crumb_<name>.txt` (to find freezes).
- Chapter 1: never call animation functions (PlayAnimation, SetAnimationMode, GetPosition, GetSocketLocation on
  an animated mesh) from the player tick - they wait for the engine's parallel animation tasks, which need
  UE4SS's lock -> the game freezes. Queue them with `late()` (runs in the crosshair widget's Tick).
- Rule of thumb: no engine errors in normal play. Each error leaks memory in UE4SS 3.0.1 and eventually crashes the game.

## Changelog

### 1.9.3
- **New online server** - rooms work again. The old server stopped letting anyone in, so the launcher now uses a new one by itself. Everyone in a room needs 1.9.3.
- **Chapter 5: short internet dropouts** - what you do while your connection is gone now reaches your friends when it is back.
- **Less memory** - the mod no longer uses more and more memory in long sessions.

### 1.9.2
- **Around 150 sync bugs got fixed** - doors, levers, puzzles, minigames, tapes, batteries, checkpoints. The full list is in FIXED_SYNC_BUGS_1.9.2.md.
- **Chapter 2 is the big one** - Musical Memory, Whack-a-Wuggy, Barry's cart, PJ, the Molding Room, Mommy's chase and the train are now one game for all of you.
- **Chapter 1** - Storage can't get stuck any more, puzzle doors open for everyone and Load Game keeps your progress.
- **Chapter 3** - phone calls, tapes, DogDay, the Office, keys, batteries and cable cars are shared properly.
- **Chapter 5** - doors, scanners, levers, keypads and the story steps really work for your friends, and F6 takes you to a friend in another level.
- **Internet dropouts** - a short one no longer breaks your session, and doors are not swapped afterwards.
- **Fewer crashes** - the random crash after a respawn, the freeze after loading in Chapter 1 and the memory that kept filling up are fixed.
- **Launcher** - proper text boxes with copy and paste, fits on small screens, safer updates, finds Chapter 2 in Steam's shared folder.

### 1.9.1
- **Fewer crashes** - found and fixed a crash in UE4SS itself (the mod loader) that could hit at any moment in Chapters 1-3.
- **Chapter 3: CatNap chase in the GPZ** - when it starts for one of you, the real chase now starts for the other one too.
- **Chapter 3: batteries** - your friend now sees the blue battery in your hand, and batteries are held at hand height. In the final fight every battery is in the same place for both of you.
- **Chapter 3: CatNap fight** - no more deaths by an invisible CatNap. You see each other's flares, if one of you wins you both get the ending, and if you die you come back to the fight.
- **Leaving the arena is deadly** - for both of you. CatNap comes for whoever runs away!

### 1.9.0
- **Chapter 1: fewer crashes** - removed a background check that was probably behind the recent crashes.
- **Chapter 3: CatNap fight** - CatNap now walks for your friend too instead of standing in a T-pose. Power for the green hand works for both of you, and a CatNap that isn't really there no longer kills you.
- **Chapter 3: batteries** - stay in your friend's hand and sit straight in the socket.
- **Chapter 3: CatNap chase in the GPZ** - should now start for both of you, even if you came by F6 without the blue battery. Tell us if it doesn't!

### 1.8.9
- **Chapter 3: CatNap chase in the GPZ** - when one of you takes the blue battery, CatNap comes for both of you.
- **Chapter 3: elevator to the final fight** - no longer leaves without your friend. Everyone rides their own elevator, so step in and press the button yourself.
- **Chapter 3: Counselor's Office** - putting in the battery knocks you both out and you both go to the dream.

### 1.8.8
- **Chapter 1: power room cover** - tear off the cover in front of the breakers and it falls off for your friend too.
- **Chapter 3: pull platform in the Final Encounter** - moves for everyone while you pull it.
- **Chapter 3: gas mask** - when one of you takes it, it's gone from your friend's world too. And when you put it on, your friend sees you wearing it.
- **Chapter 3: Limon in the School** - stays where you put it, for everyone.
- **Chapter 3: cable car** - when your friend rides it, you see them in a car instead of flying through the air. Your own car stays at the station for you.
- **Chapter 3: CatNap fight together** - start it together, batteries put in by either of you count for both, either of you can pull the hatch shut, the cage door opens for both. If one of you dies, the other keeps the fight and the progress.
- **Chapter 3: Miss Delight** - shared monster and chase in the School.
- **Fewer crashes** in Chapters 1-3.
- **F6 (go to friend)** - no more running in circles or getting stuck in the School. If your friend is somewhere only the story can reach (like the final fight), you get a message instead.

### 1.8.7
- **Chapter 3: much less delay** - levers, doors, poles and puzzles reach your friend in well under a second (was up to 2-5 s).
- **Chapter 3: hands no longer swapped** - your friend sees the hand you really shot (left / right).
- **Chapter 3: power beam** - a hand on a power source shows the glowing beam to your friend (was a thin black cable).
- **Chapter 3: the hanging platform in the Intro** moves for everyone while you pull it.
- **Chapter 3: Rocket Hand and Flare Hand** - when one of you takes the hand, the friend gets it too and the capsule is empty for everyone.
- **Chapter 3: carrying a battery** - the friend's figure holds it with its hand instead of the hand sticking out of the battery.
- **Chapter 3: no more doubled GrabPack hands** when joining (the upgrade was applied twice).
- **Split screen: game windows start at their spot** - right size and place from the first frame, no more stretching afterwards (a player's game crashed while being stretched).

### 1.8.6
- **Chapter 3: fixed a crash** when a puzzle step was shared (battery in a socket).
- **Chapter 3: doors open for your friend within about a second** (was up to 5 seconds).
- **Chapter 3: power poles** - your friend sees you turn them, their aim laser, and that they light up with power.
- **Chapter 3: batteries and everything you drag** (blocks, tables, barrels) move live for your friend and stay where you leave them.
- **Chapter 3: draggable platforms** (rocket pad, rail platform) move for everyone while you pull them.
- **Chapter 3: grab turrets, toy cars and pressure plates** are shared.
- **Chapter 3: your cable around power poles is shown to your friend.**
- **Chapters 1 + 2: power poles light up for your friend**, and your friend's cable glows green and wraps around them.
- **Chapter 2: rising platforms, power gates and the charged green hand** are shared.

### 1.8.5
- **Chapter 2: fixed crashes** - when dying and respawning, around Wack-A-Huggy and the train while areas load for your friend, and in the pause check.

### 1.8.4
- **Chapter 3: much more is shared** - tested area by area with two games:
  - **batteries:** where a battery is put down (for example in a socket), it lies there for your friend too
  - **green power:** a green receiver your friend charges gets the power on your side too
  - **levers both ways** (the cable car levers in the Dome were never shared when pulled down)
  - **more doors:** doors that were counted like buttons, sliding and pull doors (Home Sweet Home, Bridge, the door behind the first hand scanner), doors the game locks again after loading
  - **puzzle results:** when a puzzle is solved (power cable, battery socket, hand scanner) the game runs the same result for your friend - for example the turnstiles in the tunnels
  - **tapes and keys** your friend picks up are gone for you too
- **Chapter 3: hands no longer swapped** - your friend's left hand is the left hand on your screen too.
- **Same game settings with and without the mod (Linux / Steam Deck).**

### 1.8.3
- **Report bugs right from the launcher:** press **Report a bug** on a chapter page, describe what happened and send it - your log goes along automatically, straight to our Discord.
- **"What's new" only shows on a chapter's main page**, not in the menus.
- **The launcher opens bigger**, so the chapter name never runs under the buttons.
- **Chapter 5 is marked TEST** - it's still being tested.

### 1.8.2
- **Fewer messages:** "... opened a door", "... reached a checkpoint" and similar are off now. Turn them on in the chapter settings (Display): **Friend activity messages**.
- **The "PoppyCoop v... code" line only shows when the game starts**, not after every load.
- **No more false "no connection" warning while your friend loads an area.**
- **Chapter 3: your friend no longer floats in the air on the moving pistons at the start.**
- **Chapter 3: no more white screen during the ending.**

### 1.8.1
- **Chapter 3: everyone can finish the game now.** When one player beats CatNap, the others get the win too - the elevator takes them down to the ending without fighting him again.
- **Chapter 3: the elevator in CatNap's arena no longer leaves without you** - each player presses their own button.

### 1.8.0
- **Chapter 3: checkpoints are shared properly now.** If your friend is further ahead, you get their checkpoint - nobody gets set back.
- **Fixed lag spikes with the map** (Chapter 2, same fix in Chapter 1). The map no longer makes the game wait for the graphics card.
- **Chapter 3: fewer hiccups with your friend's figure** - it is only moved when your friend actually moves.
- **Crash reports are more accurate:** they now show the mod version you crashed with and no longer send an old log.

### 1.7.9
- **Chapter 3 co-op is here (BETA).** See your friends, shared doors, levers, items, upgrades, story progress and checkpoints, F6 teleport (also into other areas), ping, chat, respawn at a friend.
- **New Chapter 3 map:** colour pictures of the areas, with your friends and pings on them.
- **Tidier chapter settings:** tabs for World, Players and This PC.
- **Map options:** 15 / 30 / 60 updates per second and three quality levels. Map switched off now really means no map.
- **Your Steam launch options work now,** and there is a field for your own ones.
- **The mod only runs when you start from the launcher** - starting via Steam gives you the normal game.
- **Fixed:** a short freeze every second with the map, and a Chapter 3 crash. The 60 fps limit and the unused flashlight key are gone.

### 1.7.8
- **New: map (Chapter 1 and 2).** Switch it on in the launcher (chapter settings: "Minimap") or press **N** in the game.
  - **Minimap** in the top right corner: it moves with you and stays north-up ("N" at the top). You are a white triangle pointing where you look, your friends are triangles in their colour (two friends with the same colour get different ones).
  - **Big map with M** in the middle of the screen (see-through): it zooms out by itself so your friends are always on it (up to 200 m) and has a legend under it ([colour] = name, white = You). It closes by itself when you open the pause menu. If M is already taken in your keys, the mod picks a free key and tells you which.
  - The picture is a **floor plan from above in the surfaces' own colours**, without light: dark corridors (flashlight parts, chases) are as readable as lit rooms, no light spots, fog or glare. It follows your floor, not your height - jumping, boxes and steps don't change it, a real floor change (2.5 m) does, and it never shows the ceiling.
  - **Pings (T) only show on the map now** as a red "!" for 10 seconds (no text marker in the world any more); friends get "<name>: pinged a spot 12 m away (see map)".
- **You see when a friend's game hangs or loses its connection:** after 5 seconds without updates "<name>: no connection for a few seconds", "<name>: is back" when they return - and "<name>: is in the pause menu" when they only paused.
- **Close the game from the launcher:** while the game runs, PLAY turns into a red **CLOSE** button (normal close request first, so the game can still save). With "Several games at once" PLAY ANOTHER stays and every game window gets its own small "× Window 1 / 2 / ..." button.
- **Developer mode (Launcher settings):** "Record your movement" and "Replay recorded movement" only show (and only work in the game) when it is on; with it off their keys are free again.
- **Fixes:**
  - Chapter 3-5 crash: opening / closing the chat used the Chapter 2 version of an engine call; every try failed and after a few minutes the game crashed (reported in #crashes).
  - Chapter 1: friends' GrabPack hand no longer turns into spikes from a few metres away.
  - The mod no longer slowly stops after a while: a game function it can't hook is never tried again (each failed try used up a little memory inside UE4SS until "C stack overflow").
  - Launcher key settings: all keys fit again, the minimap / big map keys follow the mod's free-key rule.

### 1.7.7
- **Chapter 2: the 2-3 second freezes are gone.** When you entered a new area the mod hooked hundreds of game functions in one go (each costs a few ms). It now spreads this over many frames and hooks about half as many functions in Chapter 2. Several scans that ran every 30-60 s are cheaper or rarer, so there are fewer small stutters too.
- **Chapter 2: crash fixed (the most common one since 1.6.5).** When a friend's GrabPack cable changed colour (power on/off), the mod could hand the game a material that had already been freed - a crash for one or both players. Every cable part now keeps its own material.
- **Chapter 2: levers no longer flip back and forth** when the two games disagreed about them; they are synced by pulling, not by their position.
- **Button presses are applied once on the friend's side** (they were applied twice, so switches undid themselves), presses pulled again quickly are no longer dropped, and the friend's progress you get when joining (doors, items, green hand) is no longer thrown away when you spawn at the first checkpoint.
- **Fewer falls out of the map:** the mod never unloads an area you stood in during the last minute, F6 waits until there is real floor next to your friend and puts you behind them (not into a wall), and if you still fall you are put back where you were. Your friend's invisible collision blocks no longer float 50 m under them.
- **"Can't change settings" fixed:** a settings save the game had left empty (game closed while saving) is moved aside so the game makes a new one, the mod's message boxes no longer catch mouse clicks over the game menu, and the launcher now closes the game properly instead of killing it.
- **Lighting:** the repair of the old performance-mode leftover runs once more and goes through the game's own settings so the game doesn't undo it.
- **"Subtitles":** the "is watching a cutscene" message no longer shows while you are in a cutscene yourself.
- **Chapter 1:** two scans that ran every 0.5 s / 3 s all session now run rarely (smoother fps), respawns no longer scan everything in one frame, and a few objects that could be freed while an area streamed out are looked up fresh (crash protection).
- **Chapter 2: rooms no longer go dark / grey for your friend.** Lamps switching off in one game were switched off in the other game too, so a room was dark and only your own light lit it up ("grey, black and white around us"). Each game now keeps its own lamps, like in the normal game.
- **Chapter 2: the mod no longer stops working after a while.** A minigame hook that could not be set was retried every 5 s, and each failed try used up a bit of memory inside UE4SS until the mod crashed with "C stack overflow".

### 1.7.6
- **Chapters 3-5: fewer crashes when a level loads.** The mod no longer loads shapes for the friend figures while the game is still loading a level (in Unreal 5 that could end in a crash, seen in several Chapter 3 reports). Figures use shapes the game already has.
- **Chapters 3-5: crash after a level change fixed.** The mod's update loop (used in chapters without their own player tick, e.g. Chapter 3) kept touching friend figures of the old level after a level change. It now notices the new level first and rebuilds the figures.
- **Chapter 3: friend figures get their colour again** without an error every two seconds in the log (those errors could add up to a crash).
- **Dark, flat lighting after the old performance mode is repaired automatically:** if you had performance mode on before 1.7.5, the game kept the lowered shadows, effects and foliage even after switching it off. The mod spots exactly that leftover once and puts them back to high. Graphics you set lower yourself in the game menu are left alone.
- **Performance mode keeps your own graphics:** it remembers your values before lowering them and puts exactly those back when you switch it off (before, it could even raise settings you had lower on purpose, e.g. shadows at 0 for speedruns, which made the picture dark). It now only lowers, never raises.
- **Chapter 1: crouching friends no longer float** - their figure was lifted about 30 cm when they sneaked; now it squats on the floor.

### 1.7.5
- **Chapter 5 co-op (beta)** by MushyMeow: friends show up as figures in their colour, and levers, valves, breakers, hand scanners, buttons, doors, power, keys and story progress are shared, with popups when a friend uses something. Carried puzzle objects and chases aren't yet. The launcher installs the newer UE4SS that Chapter 5 needs by itself.
- **Chapters 3-5:** friends show up as figures in their colour.
- **Steadier long sessions:** fewer engine errors (each one costs memory and adds up to a crash), and loading an area causes a smaller hitch.
- **Chapter 5 - fixed while testing:** friends were invisible (the own position couldn't be read in Chapter 5, so nothing was sent) - now you see each other as figures with names.
- **Chapter 5 items:** picking up a key, note, tape or collectible gives it to everyone and removes it from the friends' world (before, keys stayed for the friend only - locked doors close again by themselves). Friends who join later get everything found so far.
- **Launcher finds Chapters 3 and 5 by itself** in the new Steam layout (all chapters inside the "Poppy Playtime" folder).
- **Performance mode no longer sticks:** it lowered shadows, effects, post processing and foliage, and the game saved those values, so the picture stayed dark and flat even after switching it off. Now switching it off puts them back to high the next time you play.

### 1.7.4
- **Chapter 1 VHS tapes:** when a friend puts a tape into a recorder, it goes in for you too - the tape slides in and the film plays in both games (before, the tape only vanished from your inventory).
- **Chapter 1 tapes on the floor:** when a friend picks up a tape, it now disappears from your world too (before, it often stayed lying there).
- **Chapter 1 red + blue hand scanner** (the double scanner in the room with the red hand, and in the Hub): when one player completes it, it is completed for everyone - also when you load that area later or join later.
- **Different settings warning:** if a friend in your room plays with other switches (speedrun, harder enemies, shared items...), the game tells you, and the launcher shows their settings with a button to take them - the game then restarts by itself and joins the same room.
- **Start message:** when you get into the game, a short line shows the mod version and your room code.
- **Teleport (F6):** holding the key no longer fires hundreds of teleports (one per second at most).
- **Crash reports** now say when the crash happened and when it was sent. If the game log is still locked right after a crash, the launcher tries again a few times; if it still can't be read, the report says why.

### 1.7.3
- **Fixed (Chapter 1): your friend got pulled back to the power puzzle** (the one after the red hand and the breakers). Solving it starts the game's ride, and the mod re-ran it in the friend's game every time that area loaded again - wherever they were. Power puzzles are now only shared while the other player has the puzzle loaded, never re-run later.
- **Chapter 1 Make-A-Friend levers:** when a friend pulls a toy tube lever, the lever goes down and the flap opens in your game too (before, only the parts came out).
- **Fixed (Chapter 1): black corridor behind the power room door** (Steam Hallway) when the friend switched the power on. The hallway and the storage room now load for you whenever a friend has them.
- **Chapter 1: "Keep friends' areas loaded" is ignored** - a friend's chase areas loaded in the background ran their scripts in your game.

### 1.7.2
- **Launcher: "What's new" lists every update.** Pick a version on the left to see all its changes on the right (scroll with the mouse wheel), like the Logs page.
- **Friends: Invite.** Next to an online friend: Invite - they get a notice in their launcher and join your room with one click (needs the friends server update).
- **Friends: Join starts the game right away** in the friend's chapter and room - no more copying codes and pressing PLAY.
- **Friends: room codes show up much faster.** The launcher tells your friends right when you start or close a game and checks every 10 seconds while friends are online (before: up to a minute).

### 1.7.1
- **Fixed (Chapter 1): your friend got teleported back to the power room** whenever you respawned or pressed Load Game. The game's checkpoint-loading script was sent to them and ran in their game.
- **Fixed (Chapter 1): out of bounds on the conveyor after Make-A-Friend** (the vents were not loaded for the player who didn't scan the doll). Loading the next area is shared again; only unloading / hiding is not.
- **Fixed (Chapter 1): invisible wall and Huggy staring at you** - the Huggy chase start (Huggy, his lights, the walls closing the way back) is no longer sent to the other player; each game starts it when its player gets there.
- **Chapter 1 breakers:** the blue one on top now disappears for the other player too, and breakers a friend picks up stay in your inventory (the game's own moving of the item was sent back and took it away again).
- **Fixed: interacting with the code pad removed it for the other player** (1.7.0). Picked-up things are only removed for others when they really went into the inventory.

### 1.7.0
- **Chapter 1: doors no longer shut in front of you.** When the game closed a door behind one player (Huggy chase, Make-A-Friend), the door closed for everyone - the other player was locked out. Closing is now only local.
- **Chapter 1: no more falling through the floor / invisible walls / out of bounds** after a friend moved on. A friend's "unload this area" was applied to your game while you were still in it. Each game now loads and unloads only for its own player.
- **Chapter 1 Make-A-Friend:** the levers (toy tubes) are synced; the toy machine no longer starts by itself or drops extra grey boxes in the other game.
- **Picked-up things that the game spawns** (breakers, the Make-A-Friend doll) now disappear for everyone too.
- **GrabPack hands:** if anyone in the team has a hand, you get it too - also after joining later or Load Game into a friend's checkpoint.
- **Flashlight on F** (Chapter 1) - e.g. after F6 into the Huggy chase. Changeable in the launcher's key settings.
- **"Host on this PC" with several games on one PC:** the second game joins the first by itself (no more switching servers).
- **Crouching friends** no longer sink into the floor (Chapter 1).
- **Fixed: a crash right after respawning.**

### 1.6.9
- **Chapter 1: "Load Game" starts at the team's furthest checkpoint.** If a friend is further (e.g. at Make-A-Friend), pressing Load Game in the main menu loads that checkpoint for you, at its normal spawn point. Only on that button - nothing happens by itself after a death.
- **Chapter 1: the breakers in the red hand room have the same colours on the same spots for everyone.**
- **Chapter 1: Huggy's key and other picked-up things (the Make-A-Friend toy...) disappear for everyone** once one player takes them. This now also works in Speedrun mode.
- **Chapter 1: the vent door that opens when Huggy is triggered opens for everyone.**
- **Fixed (Chapter 2): a crash where the mod asked the game about a door part from inside a game event.**
- Fixed: after an area loaded, friends' figures in Chapter 2 could lose their cable parts.

### 1.6.8
- **Chapter 1: the breakers ("batteries") in the red hand room are synced.** The game puts them on random spots, different in every game. Now everyone gets the same spots, and a breaker one player picks up disappears for everyone.
- **Fixed (Chapter 1): the blue hand box stood open after "New Game".** A friend leaving their game for the main menu opened it. The box is no longer synced (the blue hand itself is still given to everyone).

### 1.6.7
- **Fixed (Chapter 1): both players crashed in the Steam Hallway when Storage loaded** (the area with the red hand). Walking through the hallway unloads the power room; the mod still held on to parts of it and read them after the game had freed them. It now looks everything up fresh.
- The players' figure paint and animations are looked up fresh too, so they can't point at something an unloaded area took with it.

### 1.6.6
- **Fixed (Chapter 1): the power room short circuit only happened for the player at the scanner.** When one player puts the hand on the scanner and the power shorts out, it now shorts out for everyone.
- **Fixed (Chapter 1): restoring the power only worked for the player who solved the puzzle.** The others had to do it all again. Now the whole power-up (scanner, lights, doors) happens for everyone.
- **Fixed: another Chapter 1 crash a little while after an area was loaded or unloaded** (e.g. after the power room). The mod used remembered parts of objects the game had replaced.

### 1.6.5
- **Fixed: Chapter 1 crash for both players after the power / hand scanner part.** The mod touched parts of an area the game had just unloaded.
- **Fixed (Chapter 1): hand scanners still weren't synced when both players had power.** A power event from a friend made the game hold back its own scans for a few seconds. Now every scan goes through - the other players see the charge bar and the roll-up door opens for everyone.
- **Fixed: "New Game" didn't reset everything.** Door leaves, hatches (e.g. the blue hand hatch), gates and moved props were put back where they were left in the old game. A new game now starts completely fresh, also when a friend is further.
- **Fixed (Chapter 2): the furnace doors flickered open and shut and Mommy could get through.** They move by themselves now, as in the normal game, and aren't re-opened after you die.

### 1.6.4
- **Fixed: crashes after dying, respawning or teleporting to a friend** (mostly Chapter 2). The mod touched game objects while the game was tearing the level down. It now stays quiet during these moments; what your friends did meanwhile is applied right after.
- **Fixed: crashes in Chapter 1 shortly after a roll-up door opened** (both players crashed).
- **Fixed: sometimes nothing was synced any more after joining.** A game could start treating everything its own player did as coming from a friend and stopped sending doors, codes and scanners.
- **Chapter 1: hand scanners are synced live.** When one player puts the hand on a scanner, the other players see the same scan (charge bar, sound) and the door opens for everyone.
- **Chapter 1: the door behind the security code opens for everyone** when one player enters the code.
- **Fixed: after "New Game" the door behind the code stood open.** A new game now also forgets the keys and the friends' old progress (doors, items, hand) - what they do from now on still comes through.

### 1.6.3
- **Fixed (Chapter 1): roll-up doors behind hand scanners didn't open for the other players.** When one player used the blue hand scanner (or the two-hand pad / the power room pad), the scanner turned green for everyone but the door only opened for that player. The doors themselves are synced now - however they were opened. Players who join later get them open too.
- **Fixed: after "New Game" doors stayed open** (e.g. the hallway door after taking the blue hand). The mod remembered everything that was opened before and opened it again in the new game. Now a new game starts with a clean slate; Load Game and respawns still restore everything as before.
- **Split screen:** with "Several games at once" (launcher settings) the game windows are placed for you - left / right, top / bottom, or one per monitor - without frames, and kept in place (they don't jump around any more when you click into the other one).

### 1.6.1
- **Friends (new):** every player has a friend code like `Max#12345` (Friends page, bottom left). Send a friend request with it - once it's accepted you see when your friends are online, which chapter and room they're in, and can join them with one click. Players you played with show up under "Recently played with".
- **Crash reports (new, only if you allow it):** at the first start the launcher asks whether it may send a crash report when the game crashes - the error, the end of the mod's log, the mod version and your Windows version, without user names. It helps us fix crashes. Change it any time in the launcher settings.

### 1.6.0
- **The co-op mod is only active when you start the game with PLAY in the launcher.** Started from Steam or the game's exe, Poppy Playtime is completely normal again - handy for solo runs. Other UE4SS mods keep working.
- New launcher setting **"Co-op without the launcher"**: turns co-op on for Steam starts too - for the Steam Deck game mode.
- **Logs page:** long logs can be scrolled now (mouse wheel over the log, Page Up / Page Down, Home / End) - the whole session, not only its end.
- **Fixed: a player could show up twice** after their connection dropped and came back (the old figure stayed). Late position updates of a player who left are ignored now, and a player who rejoins replaces their old figure.
- **Fixed: "X has an older mod version (before 1.4.8)" spam** on shaky connections. The mod asks for the version again before warning, and warns only once per player.

### 1.5.9
- **Linux & Steam Deck: AppImage.** Download `PoppyCoop_Launcher.AppImage`, make it executable and double-click it. It finds Steam and Proton by itself and runs the launcher like a normal app. Games start exactly like from Steam.
- **Proper window bar on Linux:** under Proton the launcher now draws its own dark title bar instead of the old Windows 95 one (drag to move, double-click to maximize, resize at the edges).
- **Fixed: "Report zip" on the Logs page didn't work on Linux / Steam Deck.** It works everywhere now; on Linux the zip is saved in the launcher folder.
- **What's new** is a real page in the launcher now instead of a message box.

### 1.5.8
- **New: Logs page** for every chapter (button next to *Settings*). It lists your last game sessions with date, length, mod version and error count. Sessions that ended in a crash are red and show the crash message. One click copies a short report for Discord, or makes `PoppyCoop_report.zip` with the log, the crash report and the network logs. The launcher keeps the last 15 sessions per chapter, so a crash log isn't lost any more when you start the game again.
- **Chapter 2 is out of beta.**

### 1.5.7
- **Fixed: doors, levers, items and checkpoints stopped syncing after a while** (both chapters). After a short connection hiccup the game sent its whole world state at once and the network helper threw it away. Messages are now bundled and sent in portions.
- **Fixed: crashes after respawning or Load Game** - the message boxes of the old world were still being used.
- **Chapter 1: checkpoints are shared again, instantly** - Load Game and respawns put you at the furthest checkpoint anyone reached.
- **Chapter 1: keys and doors are shared**, and a player who joins later (also after a crash) gets everything that was done before.
- **Pullable objects** no longer spin wildly on the other player's screen.
- **Speedrun mode** (Chapter 1 settings): only what a run needs is shared, best fps. Switches you change afterwards stay as you set them.
- **Automatic updates:** from this version on the launcher updates itself when it starts (Launcher settings → Automatic updates). Works on Linux / Steam Deck too.
- **Crash logs are kept:** the last game's log is saved as `UE4SS_previous.log`, and "Report a problem" adds it and the game's crash report to the zip - send it to us after a crash.
- Chat: the text you type is readable now. The launcher window can be resized.

### 1.5.6
Small Chapter 1 update.
- **Speedrun mode (Chapter 1):** a new switch at the top of the Chapter 1 settings. Only what a run needs is shared
  (doors/switches/puzzles, inventory and keys, GrabPack hands, checkpoints); picked-up items, pullable objects,
  friends' areas, monsters, harder enemies, footsteps and solid friends are off, performance mode is on.
- **Chapter 1 checkpoints are shared again:** the furthest checkpoint anyone reached is saved in every game
  (forward only), so "Load Game" or a respawn puts you at your friend's checkpoint.
- **Chapter 1 keys are shared** (Giftshop key, Simon room key, security...): a key one player picks up is in
  everyone's inventory, a key used up is gone for everyone, and dying/loading never takes a team key away.
- **Chapter 1 doors open for everyone again** - opened by hand, key or code.
- Launcher window can be resized and maximized and remembers its size.

### 1.5.5
Merge of 1.5.0 (Chapters 3-5, Nucleus Co-op) with the new chat and message UI.
- **Experimental Chapters 3-5** and **several games at once** (Nucleus Co-op / split screen) - see Settings above.
- **Messages in boxes** at the left edge instead of the yellow text at the top; **status panel** at the top right (F11)
  with deaths per player and checkpoint split times.
- **Chat menu (Y):** 1-8 quick messages or type your own text; chat commands (`/help`). Friends nod or cheer on
  quick messages.
- **Friends are solid** from every side (you can stand on their head), their flying red hand is no longer mirrored.
- Chapter 2: **shoot your hand at a friend** to pull yourself to them.
- **Spectator camera:** after dying you watch a friend until you respawn.
- Friends see when you **watch a cutscene**; a tape in the VHS recorder plays for everyone standing there.
- New switches: **Performance mode**, **Harder enemies**, **Shared monsters (experimental)**.
- Keys apply to every chapter; status moved from F10 to **F11** (F10 is the console).
- Launcher: updates itself, figure preview, "Played with" names, problem report zip on the desktop,
  `--play` command line.

### 1.4.8
- **One game for everyone:** levers, switches and the Game Station lights now work for everyone (the level's own
  lever events are shared, e.g. the first power lever lights up the whole Game Station for all players).
- **Following a friend (F6):** if your friend is further ahead, F6 first loads their checkpoint (chases and won
  games are over for you too), then puts you next to them. No more being "caught" after you already arrived.
- **Chases:** when a friend escapes a chase you are still in (Statues, Mommy's chase), you are brought to them
  automatically after 3 s (launcher switch "Follow out of chases").
- **Fixed deaths from falling through the floor** when a friend reached a checkpoint or loaded a game room, and a
  friend's minigame (Statues, Mommy) no longer hunts you somewhere else. Friends' areas are no longer kept loaded
  in the background by default (switch "Keep friends' areas loaded"); F6 loads them when needed.
- **Much less lag in long sessions:** game hooks were registered again after every death and piled up (less fps
  the longer you played). Now each one is hooked once. Object scans run far less often.
- **Chapter 2 hands like Chapter 1:** the friend's GrabPack hand turns and grabs like the real one, its cable bends
  around corners like the real cable and glows green when it carries power. The friend's flashlight casts light.
- **New keys:** T = ping a spot for everyone, Y = quick chat ("Come here!", "Wait for me!", "Help!" ...),
  F10 = status (fps, ping, play time, deaths and where your friends are: "35 m at 2 o'clock").
- Stand on a friend's head to reach higher spots, optional respawn at a friend, friends' footsteps, distance on
  name tags, split time at every checkpoint, smoother figures, "Connection lost / Reconnected" messages and a
  version check when someone joins.
- **Launcher:** German / English, update notice when a new version is out, "What's new", your last room codes as
  buttons, "Show game log" (copies a short report for Discord), "Limit to 60 fps".

### 1.4.0
- **New launcher (Launcher 3.0)**, written from scratch (source in `launcher-source/`):
  - A chapter is only set up when you click it - no Chapter 1 folder needed for Chapter 2. Welcome page on
    the first start.
  - Automatic game search, including Steam's download folder (Steam-console downgrades); a clear "not found"
    page with *Choose folder* / *Search again* otherwise.
  - Chapter settings: keys and sync switches per chapter, reinstall / uninstall / change folder.
  - Server page: PoppyCoop relay, host on your own PC, or your own servers, each with a connection quality
    display (signal bars, ping, jitter, loss).
  - Launcher settings: Dark / Midnight / Light theme, accent colour, smooth animations (can be turned off).
  - Keeps your name, colour, codes and game folders from the old launcher. One exe for Windows and Proton.
- **Chapter 2 pullable objects:** everything the GrabPack can pull moves for everyone and stays where it was
  left (also after reloads and for late joiners); the train handle too.
- **Chapter 2 minigames:** Musical Memory - whoever wins, wins for everyone. Whack-a-Wuggy - everyone's hits
  add up, both games reach 40 hits and win.
- **Chapter 2 figure:** crouching players crouch on the floor instead of floating.
- **Teleport (F6)** first loads your friend's area and only then teleports you; if you still fall, you're put
  back on your friend. Areas your own game had hidden are shown again while a friend is in them.

### 1.3.6
- **Chapter 1 player figure:** mannequin with a round head (like the game's player model), jointed arms and legs,
  walk/run/crouch/jump/dead poses, in your colour, with the real Chapter 1 GrabPack (backpack, both launchers,
  hands on the tubes). GrabPack and the red hand only show once that player really has them.
- **Chapter 1 hands:** launched hands are the game's own animated hand, turned like the sender's hand and
  closed when they hold on to something. Short shots are shown too (a hand counts as launched once it leaves
  its launcher). The cable comes out of the tube.
- **Chapter 1 objects:** boxes, crates, toy boxes, blocks, chairs, tables, stools, bins, signs, brooms, toy
  parts... are shared while moved and stay where they were left (also after reloads and for late joiners).
  The pull platforms in the factory move for everyone (no more standing in mid-air).
- **Freeze fix (Chapter 1):** animation and physics calls now run after the frame's animation work (they
  deadlocked with UE4SS's lock before). The mod also no longer goes silent after a checkpoint reload.
- Launcher: old installs (e.g. the original 1.1.0 mod) are now detected as outdated and updated
  (the installed-version check compared against a constant that was never patched).

### 1.3.5
- Chapter 1: doors swing for everyone exactly as opened; code pad and hand pad synced; crash fixes for areas
  that are unloaded while you play.

### 1.3.4
- Chapter 2: launched hands turn toward where they were shot (palm to the target).

### 1.3.3
- Merge of both 1.3.2 lines (keybinds.txt / dev tools opt-in / 30 s scan + the changes below).
- 3+ players: checkpoints only move forward; the teleport key cycles through all players.
- Public rooms: incoming events are whitelisted, moving-part values are range-checked.
- Rooms are per chapter (a Chapter 2 code in Chapter 1 opens an empty Chapter 1 room). If you're alone in a
  room for 45 s, the game now tells you to check the code and the chapter.
- Chapter 2 figures: hands sit on the launcher tubes, palms forward; launched hands start at the launcher
  (they used to start at the figure's feet); the cable comes out of the tube.

### 1.3.2
- Keys can be changed in `keybinds.txt` (teleport, buddy, record, play). A launcher Customisation tab is planned once the launcher source is in the repo.

### 1.3.1
- Teleport moved from **F8 to F6** (F8/F9 are used by other mods).
- Developer tools (deep dump, exec, perf log) are now off unless a dev file exists. Normal players no longer
  get a perf log file that grows forever.
- Chapter 2: the door/lever/puzzle scan runs every 30 s instead of 10 s (still immediately after every level load),
  which cuts the small regular stutter.

### 1.3.0
- Chapter 2 playable (beta): real player figures, pose sync, puzzle sync, green hand sync, F8 teleport,
  crash fix when reloading a checkpoint, smoother launcher.

### 1.1.0
- Fixed 0 fps freezes and crashes (no more full material scans or class dumps). Player colours use one tinted
  toy paint instead of random materials. Huggy and physics sync are off by default (Huggy keeps his chase animation).
