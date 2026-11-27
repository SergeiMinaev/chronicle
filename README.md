# Chronicle

Chronicle is a character journal for World of Warcraft. It records daily
snapshots of time played, level, completed quests, gold, honorable kills, and
profession skills so you can see how your character progresses over time.

![Chronicle's quest history window in WoW Forever](images/Chronicle-quests.jpg)

*WoW Forever, shown with example quest history.*

## Install and use

1. Extract the release archive into the `Interface/AddOns` directory of the
   WoW client you play. It should contain one folder named `Chronicle`.
2. Enter `/chronicle` in chat and pick a statistic from the left-hand menu.
   Drag the title bar to move the window.

With one day of data, Chronicle shows a summary. Once there are two recorded
days, it shows a history graph. Hover over a day to see its values, **Fit**
to show the full history, or **+** and **−** to change the scale. Use
the mouse wheel or scrollbar to move along a zoomed chart.

Every history chart uses the same controls. **Total** shows recorded values
and is selected by default. **Daily** shows changes between adjacent values on
the same timeline, with the recorded values beneath it. A decrease, such as
spending gold, appears below zero. Switching views keeps the current date range
and does not change what Chronicle records.

## Supported clients

- World of Warcraft: Forever
- Classic Era (Vanilla)
- The Burning Crusade Classic
- Wrath of the Lich King Classic
- Cataclysm Classic
- Mists of Pandaria Classic

Achievement points are tracked on supported Classic clients with achievements.
WoW Forever's Legacy Challenges are not tracked.

## Saved history

Chronicle stores its history locally in WoW's `SavedVariables`. Classic uses
account-wide storage, with entries grouped by realm and character. Forever uses
character-specific storage.
