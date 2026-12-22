# Work sources

Four read-only sources for the owner's work: AFIS, Normtijden, Planon and TOPdesk. Each is a Chrome
extension that reads the page you have open, with a local helper that is also an MCP server. A model
in Amsi Lab reaches the page through that helper. None of them clicks, fills in or sends anything.

The sources are not in this repository: they hold work data. They arrive as one file,
`Amsi-Werkbronnen.zip`.

## Install

1. **Extensions → MCP → Work sources → Install Work Sources…** and choose the zip file.
2. **Load in Chrome**, once per Mac. Chrome opens and Finder shows the four folders. Paste
   `chrome://extensions` into the address bar (it is on the clipboard), switch on Developer mode and
   drag the four folders onto the page.

After a newer pack is installed, reload the four extensions on that Chrome page.

What the first step does:

- It unpacks the file to `~/Library/Application Support/nl.amsilab.werkbronnen/`. That is outside the
  app's own data, so an app update neither copies nor removes it.
- It runs the pack's own `installeer.sh` there. That script registers the four helpers with Chrome and
  builds the Python environment of Planon. It needs Node in `/opt/homebrew/bin` or `/usr/local/bin` and
  Python 3.10 or newer on the `PATH` of your login shell, and says so when one is missing.
- It points the tool servers AFIS, TOPdesk and Planon at the installed files. A server that already
  existed keeps its identity and its on/off state. Normtijden moves along when it was set up; otherwise
  choose **Set Up…** under Normtijden, because it also needs a quotations folder.
- When any of this fails, the previous version stays in place and the message says why.

Chrome does not let another program place an extension: that works only from the Chrome Web Store.
So the second step stays by hand.

## Choose sources per chat

Open **+ → Sources and tools → This chat** next to the message field. **All Off** and then one source
keeps the model from being handed every tool at once. The triangle beside the tool count chooses
single tools. The choice goes with your next message and stays with the chat. **Reset** removes it.
**All chats** shows the general settings; a chat can only use what is switched on there.

Switching a source off in a chat does not stop a check that is running in the Chrome extension.

| Source | What must be open in Chrome | A question to try |
|---|---|---|
| Planon | The start page, signed in. Leave the extra reading tab alone during a check. | Which modules were checked for this building, and how many unique elements are confirmed? |
| AFIS | The AFIS screen you want, in the active tab, with the AFIS side panel. | How many unique orders are visible now, and is that the whole list? |
| TOPdesk | The list of second-line calls in the active tab, with the TOPdesk side panel. | Use only the tool `dekking`. How many calls are in my name, and was the card history checked? |
| Normtijden | The norm website, signed in, with the extension linked. For quotations: the chosen folder. | Which view of the norm website is available now? |

## Reading the answers

- **Planon** reports finished modules and a running count per module. Ask for the building file to get
  unique inventory codes, and check the coverage per module. After an interruption, open the reading
  tab and choose **Hervat** in the Planon side panel. After reloading the extension, refresh the
  normal start page too. A wear period alone is never the remaining life.
- **TOPdesk** counts group work in the list as well. A call in your name says nothing about who
  assigned it; only the card history confirms that. A failed card check means that information is
  missing.
- **AFIS** returns only the rows the active screen shows. Open the right WBS screen for budget
  questions. A missing field means the value is unknown.
- **Normtijden** needs the quotation, the project category and supported prices for a full check. The
  connection test only shows that Amsi Lab can read the site.

## What the app keeps to itself

- Amsi Lab gives the answers of these four sources only to its own model server on this Mac, in a
  chat, a routine and a Studio run alike. When the app is set to reach that server at another address
  than this Mac's own (127.0.0.1), the tools are refused.
- That server runs the model on this Mac, or on a Mac you paired with it (Developer → MLX via
  Tailscale). In that case the answers of a work source travel to that Mac over the Tailscale
  connection, as every other chat text does. Use a model on this Mac, or switch the pairing off, when
  work data must not leave this Mac.
- A turn that used a Planon tool is not written into the saved chat or into an exported chat, and
  does not go along with later prompts: a saved chat must not become a second, unguarded copy of the
  Planon data. Ask again to get current data.

The Planon rule covers the chat only. What a model writes into a file or a work-pane document stays
there, and so do the report of a Studio run and the one-line summary of a routine run. Both rules go
by the name of the tool server: a server counts as Planon when its name starts with "Planon".

## A pack, for whoever builds one

A zip with, at its top level, `installeer.sh` and the folders `afis`, `normtijden`, `planon` and
`topdesk`, each with a `manifest.json` that holds a fixed `key` (so the extension has the same id on
every Mac). The app runs `installeer.sh` with `/bin/sh` in the final folder and passes the folder of
the previous version as the first argument when there is one.
