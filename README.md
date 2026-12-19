# BGLoop

A small World of Warcraft addon that loops battlegrounds for you: it queues the
battleground you pick, leaves as soon as the battle has a winner, and queues again
when you are back in the world.

One addon folder works on both clients. BGLoop detects the client when it loads and
keeps each client's own behaviour:

| Client                                                      | Loads                | `## Interface` |
|-------------------------------------------------------------|----------------------|----------------|
| Vanilla 1.12.1                                              | `BGLoop.toc`         | 11200          |
| Classic Era 1.14.2, played through a proxy on a 1.12 server | `BGLoop_Vanilla.toc` | 11402          |

**Server requirement:** queueing uses the server chat command `.join av`, `.join wsg`
or `.join ab`, which opens the battlemaster window from anywhere. BGLoop only works on
a server that has this command.

## The autoqueue difference (read this)

### 1.12.1: queueing is fully automatic

- `.join` is sent automatically, and the addon then joins the queue itself
  (`JoinBattlefield`) and closes the window. No key press.
- Leaving the battleground when it has a winner is automatic.
- Requeueing after you land back in the world is automatic.
- **Entering the battleground is never automatic.** This was removed on purpose, so
  nobody who forgot BGLoop was on gets pulled into a battleground. When the queue pops,
  click **Enter Battle** or press the BGLoop key.
- If the client ever refuses the automatic join, the addon prints
  `press <key> to join.` and one press of the BGLoop key does it.
- Leaving an old queue for a different battleground (and `/bgx`) takes one press of
  the BGLoop key; one press leaves all of them.

### 1.14.2: one key press per step

- Automatic: sending `.join` (opens the battlemaster window), leaving the battleground
  when it has a winner, and sending `.join` again after you land back in the world.
- **Joining the queue, accepting (entering) the battleground, and leaving queues each
  need one press of the BGLoop keybinding.** The addon prints `press <key> to join.`,
  `press <key> to accept.` or the leave prompt when a press is needed, and plays a sound
  and flashes the client when the queue pops.
- Why: in the 1.14 client `JoinBattlefield` and `AcceptBattlefieldPort` are protected
  and only work from a real hardware event (a key press or click). No addon can bypass
  this. BGLoop points the key at Blizzard's own button while a step is pending, so your
  press clicks it.
- Leaving queues goes through the minimap PvP menu: press the key twice (the first press
  opens the menu, the second clicks Leave Queue), or once if that menu is already open.

## Install

Copy the `BGLoop` folder into your client's AddOns folder:

- 1.12.1: `Interface\AddOns\BGLoop`
- 1.14.2: `_classic_era_\Interface\AddOns\BGLoop`

The folder must be named `BGLoop`. Both clients use the same files.

## Commands

| Command            | What it does |
|--------------------|--------------|
| `/bg` (or `/bgloop`) | On/off toggle. Turning on does nothing until you pick a battleground with one of the commands below; it never reuses an old pick. Turning off clears the pick. |
| `/bga`             | Pick Alterac Valley and turn on. |
| `/bgb`             | Pick Arathi Basin and turn on. |
| `/bgw`             | Pick Warsong Gulch and turn on. |
| `/bgq`             | Queue all 3 battlegrounds and turn on. |
| `/bgx`             | Turn off and leave all queues (needs the BGLoop key, see above). |
| `/bgs`             | Toggle "remember": keep your pick across zoning, reloads and relogs (on by default). With it on, BGLoop starts on with the saved pick after a reload and only sends `.join` for battlegrounds not already queued. |
| `/bgh` (or `/bghelp`) | Show the command list. |

With a single battleground picked, BGLoop never queues for two: if you are still
queued for a different battleground, it asks you to leave that queue first (BGLoop key).

## The BGLoop key

The key is the **BGLoop "Join / Accept battleground"** keybinding, whatever key you set
for it. Pressing it does whichever step is pending (accept, leave old queue, join); with
nothing pending it sends `.join` again to reopen the window.

- 1.14.2: set it in **Key Bindings > AddOns**. If no key is set, BGLoop binds **Y** on
  login, but only if Y is free.
- 1.12.1: set it in **Key Bindings > BGLoop**. If no key is set, BGLoop binds **J** on
  login, but only if J is free.

If the default key is already used, BGLoop prints which action has it and you set a key
yourself.
