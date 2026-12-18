# Taskmaster

A task list and time management addon for ArcheAge Classic. Track your daily chores or one-off tasks, and see how long each one takes. 
Back to chorin'!

## Features

- **Your own task list** (up to 25 tasks) with a done / total count and a progress bar.
- **Daily tasks** untick themselves at the daily reset (midnight US Eastern, the server reset).
- **Daily quests** can be linked to a task, which then ticks itself when you turn them in. One task can cover a whole chain, like all three Crimson Omens, under any name you like.
- Tasks can be set for **certain weekdays** only, and marked **optional** so they don't count toward the total.
- **Today**, **Session** and **Since last task** timers. Each ticked task shows how long it took.
- The session carries on across **character switches** and short **disconnects or crashes**.
- Timers **pause** while you're Away or idle.
- Adjustable background opacity, with a separate **mouse-over** opacity.
- Game-style icons, checkboxes, tooltips and settings window.

- **Timers in the title bar:** in Settings > Timers, the timers sit next to the clock icon by default, with the task count on the right to save space; untick **Show in the title bar** to give them their own lines. Hover them to see which is which. When minimized, the title bar shrinks to fit what it shows. The clock icon hides or shows the timers, also while the window is minimized, and greys out when they're hidden. The Session timer is off by default; turn it on in Settings > Timers.
- **Pop-out timers:** tick **Pop out into their own window** in Settings > Timers (or right-click the clock icon) to move the timers into a small window of their own; right-click it again to put them back. Hold Shift and drag it anywhere, such as the middle of your screen, while the task list stays at the side. Scroll the mouse wheel over it to make it bigger or smaller. The clock icon still shows and hides them.
- **Multiple lists:** keep up to 6 task lists (e.g. a quick one and a long one). Switch, add, rename or delete them under **Lists** at the top of Settings, or click the list name in the title bar to jump to the next one. Daily tasks on a list you weren't using still untick after the daily reset.
- **Sounds:** a short ding plays when a click finishes a task (quests have their own sound in game), and the settings, clock and minimize buttons play the game's own sounds. Turn them off with **Sounds** in Settings > Window.

## Using it

- **Tick a task:** click it. **All** at the top ticks everything, or unticks everything once all are done.
- **Cog:** opens Settings. The icon next to it minimizes the window to just its title bar (the cog hides while minimized).
- **Clock icon:** shows or hides the timers.
- **Move:** hold Shift and drag anywhere on the window. You can lock the position in Settings.

### Settings

**Tasks**
- Type a name and click **Add** (or press Enter).
- **Untick at daily reset (midnight ET)** is on by default. Untick it before adding a one-off task.
- **Repeat** (once up to 5x) is for tasks you do more than once a day. Each click in the list counts one (shown as 1/3, 2/3...), and the task is done when it reaches the total. Clicking a finished task starts it over.
- **Optional** tasks still show in the list but don't count toward the done/total count.
- **Days** (Mon to Sun): click days to show a task on those days only. With no days picked (the default), it shows every day.
- **Daily quests** link the task to one or more daily quests, and the task ticks itself once all of them are turned in. Once at least one is done it shows progress as a percentage, like **CR  33%**, and hovering over the task lists each quest as Done or 0/1. Start typing a quest's name in the task name box, and matching quests appear below it. Click one to link it, and the box clears. Shift+click to link it and keep the search, so you can pick several from one search (up to 6); the box clears when you let go of Shift. Then type your own name for the task, such as **CR** or **Mining daily**, and click Add. If you leave the name empty, the first quest's name is used. Click the linked quests line to unlink them. A new task named exactly like a daily quest is linked automatically. Family Quests and Guild contracts are built in. Other daily contracts are learned the first time the game shows them to you. A task named like the start of a contract, such as **Family Quest** or **Guild**, ticks itself when any contract starting with that name followed by a colon is done, for example "Family Quest: Local Stew" or "Guild: Lumber".
- **When** picks when daily tasks untick:
  - **Right at reset** (default): ticks clear at midnight ET, even if you're still playing.
  - **Next login**: playing through midnight keeps your ticks until you next log in. If you stay logged in overnight, they stay ticked.
- While Settings is open, each task shows **move up / move down / remove** buttons. Click a task to load it for **editing**, change it, then click **Save**. Click the task again to cancel.

**Timers**
- Show or hide **Today**, **Session** and **Since last task**.
- **Disconnect grace period** (5 / 10 / 15 / 30 / 60 min, default 15): if you're back within this time after a disconnect, crash or logout, your session continues. Only time with the game running counts.
- **Idle pause** (off / 5 / 10 / 15 / 30 min, default 10): timers pause after this long without moving, clicking or casting. The idle minutes before the pause still count. Long crafting or fishing without moving may count as idle, so raise it or turn it off if needed.
- Timers also pause while you have an "Away" or "AFK" buff.
- The reset button next to Session starts a new session.

**Window**
- **Lock window position.**
- **Size**: 85%, 100%, 115%, 130% or 150% for the whole window and its text.
- **Text backing** (off, light or strong, default light) puts dark strips behind the text so it stays readable when the background is see-through.
- **Background** and **Mouse-over** opacity: click a block for 10% to 100%. Click Background's first block twice for 0% (text only). Mouse-over can't go below 10%.

## Install

**Classic Addon Manager:** search for **Taskmaster**.

**Manual:**
1. Copy the `taskmaster` folder into your `Addon` folder (usually `Documents\AAClassic\Addon`). The file must end up at `Addon\taskmaster\main.lua`.
2. Enable **Taskmaster** in the in-game addon list.

## Saved data

- Tasks and settings are kept in the game's addon settings under `taskmaster`.
- Timer data (today's total and the current session) is kept in `Addon\taskmaster_session.txt` (outside the addon folder, so updates keep it), so all your characters share it. Delete that file to reset the timers.
- To use a fixed UTC hour for the daily reset instead of midnight Eastern, set `resetHourUTC` (0 to 23) in the addon settings.

## Troubleshooting

Errors show in chat as `[Taskmaster] ...`.

**Can't find the window?** Press Escape and click **Taskmaster Reset** under **Addon Options** (left of the game menu): the window (and the pop-out timers) move to the middle of the screen. The gear next to Taskmaster in the game's addon list does the same. If you have the ChatBus addon installed, typing `!taskmaster` in chat does the same. Taskmaster also pulls the window back by itself if it loads off screen, e.g. after a resolution change.

## Credits

- Many of the daily quest IDs come from [DailyAge](https://github.com/michaelqtz/aac-addon-dailyage) by Notuli. The rest, such as the Blue Salt Requests, come from the [ArcheAge Classic database](https://aa-classic.com/database/quests), the [ArcheRage wiki](https://wiki.archerage.to/na-en/db/quests) and [ArcheAge Codex](https://archeagecodex.com).
