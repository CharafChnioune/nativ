# Meeting actions and decisions

Besides the summary, Nativ keeps an action and decision list for meetings. A list belongs to a series of meetings (for example a weekly team meeting), so each new meeting can propose new items and status changes for the items that are still open.

Columns: type (action or decision), item, owner, due, status (open, in progress, done, dropped), remark and source meeting.

## How it works

1. After a meeting summary is made, Nativ asks the local chat model for decisions, actions and updates to the open items of the linked list, using a strict JSON schema.
2. Every proposal must carry a quote of at least four words that occurs in the transcript; anything else is dropped. Updates refer to existing items as A1, A2…, and unknown references are dropped. Updates that change nothing, and new items that repeat an existing one, are dropped too.
3. A meeting that is in no list yet gets its own list at once, named after the meeting, with the actions and decisions that were found.
4. A meeting that is in a list gets proposals instead: new items and changes to the open items wait in the **Actions** tab of the meeting, with their quotes. Accept or reject each line, or accept all. So checking a meeting again never adds the same items twice by itself.

**Link to action list** moves a meeting to another list, for example the list of an earlier meeting in the same series. The tab suggests one when the app, title words or known speakers match. Linking runs the extraction again against that list's open items. The meeting's own earlier list stays until you delete it.

**Check against list** runs the extraction again.

## Prepared during the meeting

Audio → Record → **Prepare During Meetings** (on by default). A meeting recording with system audio is then listened to while it runs, so that after the meeting you only read:

- **What is found.** Your microphone is "me", the system audio "the others". After about 600 characters of speech, or a minute after the first words that were not read yet, the new lines go to the local chat model with the open items of the list and what this meeting gave so far. A later change of an action of this meeting changes that action; it does not add a second one. The block **During this meeting** under the recording shows the result, and the action list the meeting belongs to (proposed from the calendar event and the known speakers; changeable there).
- **Mails.** One mail per person who got an action or whose action changed, in a fixed layout written by the app: greeting, the actions with their day, the quote of each. A mail you promise in the meeting ("ik mail Sam de tekening") becomes a draft too, with a short subject and text by the model. Only a promise in a line of your own counts. Your own actions get no mail.
- **Addresses.** From the invitation of this meeting in your calendar (only with the calendar turned on for meetings, and only the event the recording was matched to), or what you filled in once on the draft (kept with the list). What you fill in on a draft wins for that meeting, for exactly that name, and you can change it or take it away there. Otherwise everyone known by the name, in this meeting's invitation, from earlier meetings of the list and filled in by you for another name, must have one and the same address; for a first name that is everyone with that first name. An invitee with two addresses or with none that reads as an address counts as a person without a certain address. Only one plain address is kept: no list, and nothing that would add a field to a message. The receiver of a draft that already stands in Outlook is not rewritten: the draft here then says **The draft in Outlook has another receiver**. No address: the field stays empty, and you choose the receiver in Outlook. Addresses are never part of a prompt.
- **Next meeting.** A named day, with the named time or else the time and length of this meeting. **Open in Outlook calendar** opens the filled form; an invitation has no draft in Outlook, so the app never saves one.
- **Report.** Choose a **Report template** (a Word template from [Documents](documents.md)) once per list under Action Lists. A document in it starts with the recording and grows as Documents' **Listen along** does. Without a template there is no report.
- **After the stop.** The transcript of the whole recording is read as always and has the last word where the two speak of the same thing: the same item, the same text or the same words. What was found live stays beside it when the transcript still holds its quote: the model finds a part each time it reads (in the trial of 2026-12-23 the last check missed a change of owner the meeting had found, and found an action the meeting had missed). When that transcript names nobody as you, it cannot show a mail you promised; then the mail your own microphone heard stays. An answer of the model that is cut off or unreadable is an error and changes nothing, so what was found live stays too. The tab **Drafts** of the recording then holds the mails (**Open in Outlook**, **Copy**), the next meeting and the report. **Remove** takes a promised mail or the next meeting away, and a later check does not bring it back; a mail for someone's actions goes when you reject those actions. The list itself changes only after your click, as before.
- **The next meeting may start at once.** The last check of one meeting and the listening to the next run side by side; their requests to the model take turns.
- When that last check is done, the notification **Ready to read** says so. macOS asks once, at the first meeting that is prepared, whether Amsi Lab may show notifications; without that yes nothing is shown.
- The app sends nothing. A deleted recording takes its proposals and drafts along. A recording you throw away while it runs takes its report along too.

One request at a time goes to the chat model from this work: a round, the summary, the check after the meeting, the name suggestions and the agents of a document wait for each other. A round's answer is at most 4,096 tokens.

Limits: this needs a meeting recording with system audio. A meeting in one room is heard as one speaker, so a promised mail is found only afterwards, when the transcript names you. Two mails promised to one person in one meeting become one mail.

### Drafts in Outlook on the web (trial)

Not offered yet: it has not been tried with a signed-in Outlook. `defaults write io.github.charafchnioune.nativ amsi.meeting.outlookTrial -bool YES` turns it on. The first trial is one draft to your own address.

- A mail that stood unchanged for 90 seconds (checked every 45) gets a Google Chrome window of its own on [Amsi's screen](computer-use.md), opened at Outlook's address for a new message with receiver, subject and text in it (`amsi.meeting.outlookAddress` names another form address). The app reads the form back in the window it just opened; the mail counts as **In Outlook** when the text stands there. To read a page Amsi asks Chrome for the accessibility tree of its pages (`AXEnhancedUserInterface`; Chrome does not take the attribute Electron apps take) and switches that off again when it closes its windows, unless it was on before.
- Every look at a page and every piece of keys is for a window whose address bar is on the host of that address. A form that moves to another host gets nothing.
- A form that came up empty is typed field by field, only when the address bar is on Outlook's own host and the page has the form's fields. A sign-in page gets no keys, also when its address names Outlook further on.
- Each mail gets one window. When the form does not open (not signed in), no further window opens until the last round after the meeting, which tries once more.
- A mail that changes later is typed again over the old text, only in the one window that still holds the text Amsi placed. Otherwise the draft says **The draft in Outlook differs: use this text**.
- A mail that fell away gets one line, "Dropped, do not send." Amsi deletes nothing: you throw that draft away. When that mail comes back later in the meeting, it gets a new window.
- The text of a mail goes out key by key, each key only while the cursor is in the field Amsi aimed at, so one key at most goes astray when the cursor leaves it (a mail of 400 characters takes about a quarter of a minute). The address of the form is typed in pieces of at most 24 characters into the address bar of Amsi's own window, each only while that bar has the cursor. Before it types, Amsi selects what stands in the field through the accessibility of the page, with the text markers of web content, and types only when the field reports all of its text as selected (Command+A does not reach a browser in the background, and a character range selects nothing in a text of several paragraphs: in the trials of 2026-12-23 both left the old text standing). The keys are text and a plain Return; no key has Command or Control, which with Return sends. A rewrite counts only when the old text is gone.
- **Stop** in the window **Amsi's screen**, pressed at any moment after the first mail of a meeting was due, holds for the rest of that meeting: no window opens, nothing more is typed, also not the rest of an address, and Amsi's windows are left open. A Stop from before the meeting, as for a task in the chat, does not count, and the meeting does not lift it. **Pause** holds between two pieces of keys. A Pause that was already on, as from a task in the chat, is not lifted: nothing is placed until **Resume**. That window does not open by itself during a meeting (the screen may be shared): **Show Amsi's screen** is in the block under the recording.
- Nothing is placed while you work in Google Chrome yourself. After the last check Amsi closes its windows; the drafts stay in Outlook.
- This route and the SharePoint route take turns, but they share Amsi's Chrome windows: an **Update list** on SharePoint while a meeting runs takes one of the mail windows and closes the others. The drafts in the app are not touched; a mail that changes after that says that the draft in Outlook differs.
- A recording you throw away while it runs: each mail already in Outlook gets the line "Dropped, do not send." first. A recording you delete later leaves its drafts in Outlook as they are.

Known limit: a form that comes up later than the 25 seconds the app waits counts as not opened, and the last round opens the mail once more; Outlook can then hold the same draft twice. An earlier window is not taken over, because its receiver cannot be checked.

Unknown until the trial: whether Outlook keeps a filled-in message as a draft without a key, whether the fields always arrive filled, whether the form stays on the host of its address, and whether a signature Outlook adds survives a later change of the text.

## Action Lists

Audio → **Action Lists** shows every list as a table, the newest list first. In the table you can:

- filter by status;
- change a status inline;
- edit, add or delete items.

- **Import** reads CSV (comma or semicolon) or xlsx. Columns are recognised by Dutch or English headers (Actie/Action/Item, Eigenaar/Owner, Deadline/Due, Status, Opmerking/Remark, Type). An unknown status becomes open, and the original value is kept in the remark.
- **Export** writes xlsx or CSV with the columns above.

Lists are stored in `Meeting Actions.json` in Nativ's Application Support folder.

## A list that lives in an Excel file

**Link to Excel file…** makes a list from an action list you already keep in Excel, and keeps writing to that file.

1. The app finds the tab and the header row and proposes which column is the action, the owner, the deadline, the status or the "done" column, the remark, the number and the date. The header may be on any of the first 30 rows and the columns may have Dutch or English names; when no column is called an action, it is the column with the most text. Confirm or correct this once for the file.
2. Every row with an action becomes an item that remembers its row. Link a meeting to this list as to any other.
3. After a meeting the suggested changes are shown with their quotes. **Update list** takes them over and writes them into the file. In **Action Lists** the same button writes what you changed by hand.

What the file gets:

- Only the cells that changed. Styles, formulas, other tabs and everything else stay as they are.
- New actions below the last row of the list, with the look of that row, the next number and the day of the meeting when the list has those columns. An Excel table grows with them.
- "Done" the way the file writes it: its own word in a status column ("Done", "Gereed"), or its own mark in a "done" column (the tick it uses, the day when it holds dates, else a cross).
- A copy of the file as it was, first, one per update. The last five are in `Meeting Action Backups` in the Application Support folder, not beside the file: that folder may be shared.
- A deadline as a date when the column holds dates: an empty cell takes the look of the cell above it.

What the file decides:

- The file is read again before every check and every update. What a colleague changed there is taken into the list; a row they added becomes an item; a row they removed leaves the list.
- Rows are found by their text, so sorting the list or adding rows above it is fine.
- A cell that changed both in the file and in the list is not written: the line under the button says which row.
- A cell with a formula is never written over: the line says which row, and the change stays in the app's list.
- Two rows with the same text are told apart by their other cells. When a colleague changed those too, the app does not guess: the item's change is not written and the line says so.
- While the file is open in Excel on this Mac nothing is written. Close it there and press the button again. A colleague who has the file open through OneDrive or SharePoint is not seen: for a shared file use the SharePoint route below once it is released.

Not written: decisions in a tab of actions (they stay in the app's list), and rows are never deleted. A table with a totals row and a filter on the tab itself do not grow: new rows land below them. A formula or merged cell of the last row is not copied to a new row.

## A list on SharePoint (trial)

Not offered yet: it has not been tried on a real SharePoint site. `defaults write io.github.charafchnioune.nativ amsi.actions.sharePointTrial -bool YES` shows **Link to SharePoint file…**. Try it on a copy of a list first, never on the list your colleagues use.

- **Link**: paste the address of the Excel file. Amsi opens it in a Chrome window on [its own screen](computer-use.md), with your session in Chrome, and Chrome saves a copy in Downloads. The app reads that copy, moves it to the Trash and keeps its own copy in `Meeting Action Lists`. The columns are confirmed as for a local file.
- **Update list**: a fresh copy is fetched, the changes are worked out as for a local file, and Amsi types exactly those cells into Excel for the web: Control+G, the tab's name and the cell's address (`'Acties'!D7`), Return, the value, Return. No model steers here. The file is never replaced by an upload: that would undo what a colleague typed in the meantime. Then a second copy is fetched and compared: what did not arrive stays waiting in the list, and the line under the button says how many changes that is.
- Nothing is typed until the window's title holds the workbook's name, so a sign-in page gets no keys. Amsi does not sign in: do that yourself in Chrome. The browser is Google Chrome, not Chrome Canary.
- While Amsi types, the window **Amsi's screen** shows what it does. **Pause** and **Stop** there hold between two cells. After a stop, what was typed so far is in the file, and the next **Update list** types the rest.
- When the round ends, Amsi closes its Chrome window, so the workbook does not show you as present to colleagues.
- The app needs the Accessibility permission for this, as for [computer use](computer-use.md).
- The tab's name is typed too, and it comes from the file: a name Excel itself would not allow (a control character, one of `: \ / ? * [ ]`, more than 31 characters) is refused before any key.
- A value that starts with `=`, `+`, `-` or `@`, also behind spaces or a line break, is typed with an apostrophe in front, so it is never run as a formula. A tab or another control character is typed as a space: as a key it would carry the rest of the text into another cell.
- Before every key the app checks that the keys do not go to a field of the browser itself. With the address bar in focus it stops: text typed there would go to a search engine.

Known limit: the cells are found by their address in the copy that was just fetched. A colleague who inserts, deletes or sorts rows in the seconds between that copy and the last key shifts the rows, and a value can land one row off. The second copy shows that as changes that did not arrive; SharePoint's version history brings the file back.

Not built: SharePoint lists, Word documents and Planner. They follow the first trial of this route, if it holds.

Developer check on a real file: `TEST_RUNNER_NATIV_ACTIONS_TEST_WORKBOOK=<copy of the file>` runs `MeetingWorkbookTests/testARealListKeepsItsShape`, prints the columns and counts only, and writes `<name>.bijgewerkt.xlsx` beside the copy.

## Limits

- The quality depends on the local model. Measured on 2026-11-11 with GLM-4.7-Flash 4-bit on two Dutch test meetings, 3 out of 3 runs gave the right result: the decision, actions with owner and due date, "klaar" as status done, and no action for a loose idea. Check a new list anyway: every item keeps the quote it came from.
- Owners are names from the conversation or from speaker recognition; there is no link to contacts.
- Developer check: `NATIV_ACTIONS_TEST_MODEL` and `NATIV_ACTIONS_TEST_URL` (set with the `TEST_RUNNER_` prefix) run `MeetingActionsTests/testTwoMeetingsWithLocalModel` against a running local server.
