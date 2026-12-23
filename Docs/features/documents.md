# Documents: draft a document from your own template

**Documents** in the navigation column is for writing a document from a template, from a project initiation
document to a memo for the management team. You upload the empty template once, the app keeps it, and three
agents on your local chat model fill it in from what you tell them.

Everything stays on this Mac: the templates, the documents, the model and the pictures.

## Templates

Add a Word, PowerPoint or Excel template (`.docx`, `.dotx`, `.pptx`, `.potx`, `.xlsx`, `.xltx` or `.xlsm`) with
**Add template…** or by dropping it on the page. The app keeps the empty template in `Application Support/<app>/DocumentStudio/Templates` and reads what it asks for:

| In the template | What the app makes of it |
| --- | --- |
| A heading (style Heading 1 to 3) | A section the agents write |
| Text between square brackets under a heading, over one or more paragraphs | The guidance of that section. It tells the agents what belongs there, and what they write replaces it |
| A short name between square brackets elsewhere, such as `[Naam project]` | A field. Its value is filled in everywhere the name stands, also in headers and footers |
| A table | A form table. The agents fill its empty cells. A cell that holds text in the template is a label of the form and stays as it is |
| No headings at all | A house style: the agents add the sections themselves |

**Delete template** removes it from the library. A document keeps its own copy of its template, so documents
you already made stay whole.

What the app makes of a PowerPoint template is under [A presentation](#a-presentation), and of an Excel
template under [A workbook](#a-workbook).

## A document

**New document** asks for a template and a title. The document opens with the page on the left and the chat
on the right.

* Type what the document is about, or paste your notes. The **Writer** puts it in the sections where it
  belongs and fills in fields and form tables. What a section needs and nobody supplied becomes an open
  question in the chat; the agents do not make things up.
* After the Writer, the **Designer** looks at the sections that changed and adds a table, a chart or a diagram
  where the content supports one. It never changes text.
* **Finish document** starts the **Editor**, who checks the whole document against the template's guidance,
  fixes what it can and lists what is still open.
* A message you send while an agent works waits its turn. **Stop** ends the work in progress. The agents
  keep working on a document while you look at another one.
* While an agent writes, the bar above the document shows its name and the number of tokens of the reply so
  far. A full project initiation document from a page of notes takes about two minutes on Qwen4 35B; a memo
  about one.

The agents write the document in the language of the template and answer in the chat in the language of the
app. Thinking is cut off at 2,048 tokens for each reply, so an agent cannot think for minutes without an answer.

A section nobody wrote keeps the template's guidance, in the page and in the Word file, so you see what is
still to do.

## Speaking and listening along

Both give the agents the same text a typed message gives them. The speech model that dictation and recordings
use (Parakeet on `mlx-audio` by default) writes out each turn on this Mac; nothing leaves it.

* **Speak** (the microphone beside the message field): talk freely. A turn ends at a pause of 0.6 seconds and
  appears in the chat. Nothing is recorded. Press the button again to stop.
* **Listen along** starts a meeting recording with system audio, the same recording the Audio page makes, so
  a Teams call on this Mac is heard on both sides. Your microphone is "me", the system audio "the others".
  The recording can be paused and stopped here, in the menu bar and on the Audio page. The same turns feed
  [what the app prepares during a meeting](meeting-actions.md#prepared-during-the-meeting).
* A Mac on its speakers plays the others into its own microphone. A turn of the microphone that falls inside
  their speech is left out, so their words do not come in twice. What you say while someone else talks is in
  the transcript afterwards, not in the live text.
* The Writer starts when about 600 characters of speech have gathered, or 30 seconds after the first turn,
  and then keeps going while people talk. **Update now** starts it at once. The Designer follows when the
  Writer has caught up, and after three Writer rounds at the latest.
* A red bar shows for as long as the app listens: above the chat, and on the overview when another page is open.
* After a meeting the app processes the recording as always (transcript with speakers, summary, actions).
  The **Editor** then checks the document against that transcript, which is more accurate than the turns
  written out while the meeting ran. Of a long meeting it reads the first 48,000 characters, about an hour.
* The chat model and the speech model run side by side. One reply of an agent takes at most 16,384 tokens, so
  the chat model's request leaves memory for the speech model, and a turn the server refuses is tried three times.
* When writing out the turns fails during a meeting, the recording goes on and the document is brought up to
  date from the transcript afterwards. **Stop** stops the agents; speech they had not written yet stays in the
  chat and, in a meeting, reaches the document with that transcript.

The document follows the conversation with a delay of one Writer round: one to two minutes on Qwen4 35B.
One document listens at a time.

## Tables, charts and diagrams

A table gets a header row in the template's main colour. Charts (bar, stacked bar, line, area, pie, donut,
scatter, radar) are drawn with ECharts from the numbers the agent gives; diagrams (flowchart, planning as a
Gantt chart, timeline, mind map, sequence, state) with Mermaid from the source the agent writes. Both use the
template's colours.

A diagram is drawn before it goes into the document. When it cannot be drawn, the agent gets the reason and
corrects it.

The page that draws them ships inside the app (`Sources/Nativ/Resources/DocumentStudio`) and runs in a web
view that loads nothing from a network. What the model wrote arrives there as data: text is set as text, a
chart is built from its numbers, and Mermaid runs in its strict mode.

## The Word file

**Open in Word** and **Save as Word…** write the document in the layout of the template: title block, table
of contents, signature block, headers, footers and styles stay as they are. New text takes the style of the
template's own body text, a subheading the heading style one level down, and pictures are placed at most as
wide as the text, with three pixels per point.

When the template has a table of contents, Word asks on opening whether it may update the fields, and then
whether to update the whole table. Answer **Yes** and **Update entire table**: the page numbers and new
subheadings are then right. A template without a table of contents opens without a question.

## A presentation

A PowerPoint template (`.pptx` or `.potx`) works the same way, with slides as sections.

* Every slide with a title and a text box is a section. The text the template has on the slide is its
  guidance. A slide without a text box stays as it is.
* A slide whose title is still to fill in (`XXXX`) goes by its number, "Slide 1". A heading as the first block
  of a slide sets its title.
* The agents can add slides. A new slide is a copy of a template slide with its title, text box, date, footer
  and slide number, so it has the template's layout.
* Each table, chart and diagram gets a slide of its own behind the slide it belongs to. Its caption is the
  title of that slide when it fits on one line; otherwise the slide goes by the title of its section. A table
  takes the template's own table style.
* Text that does not fit the text box goes on to a next slide with the same title. The fit is an estimate
  from the size of the text box and of the letters, on the careful side: PowerPoint does not shrink text when
  it opens a file.
* A slide nobody wrote keeps the template's text. Ask in the chat to leave a slide out: it is then gone from
  the file, with its notes. Writing to it again brings it back. A slide another slide links to stays in the
  file as a hidden slide.

The page on the left shows the slides as one document; the slides themselves are in **Open in PowerPoint**.

## A workbook

An Excel template (`.xlsx`, `.xltx` or `.xlsm`) is a form of cells. Every visible tab is a section. Old `.xls`
and `.xlt` files are not read: open one in Excel and save it as `.xlsx` or `.xltx`.

* The agents see each tab as a map of its cells with their addresses, and fill them by address. The page shows
  the rows that hold something, with the filled cells marked in yellow.
* Where a form has a print area, the form is what lies inside it.
* A formula, a heading that ends with a colon and a short label without digits in the first column stay as they
  are. Other text the template holds, such as an example value or an explanation, can be replaced.
* A cell that gets its colour from a word, by a colour rule or a list of choices, takes one of those words.
* A number is written as a number, and a date or percentage as such when the cell is formatted that way. Styles,
  merged cells, formulas, colour rules and macros stay as they are; Excel works the formulas out again on
  opening. A filled-in `.xltx` is saved as `.xlsx`.
* Charts and diagrams are pictures on an extra tab. The agents add one where the numbers support it, or when you
  ask; ask to take it out again and it is gone.

## Numbers for Power BI

**Export → Numbers as Excel…** writes every table, chart and planning of a document, of any kind, as a workbook
with one tab each. Each is an Excel table with numbers, dates and percentages typed, so the Power BI service
takes it after an upload and you build the report there. The app does not sign in to Microsoft.

A planning is read from the Gantt source the agent wrote. A planning with a line that cannot be read is left out
of the export, and the app says which line.

## A questionnaire for Forms

**New document → Questionnaire for Forms** needs no template. Say what you want to ask; the agents make the parts,
the questions and their answer choices, and no pictures.

**Save for Forms…** writes a plain Word file. In Microsoft Forms choose **Quick import** and pick it. Forms takes
titles, choice questions and open questions, at most 10 MB, and converts English better than Dutch; check the
result there. The app does not sign in to Microsoft and sends nothing.

## Visio and Project

**Export → Flowcharts as Visio…** writes every flowchart and organisation chart as a `.vsdx` with real shapes
and connectors that stay joined when you move a shape, one page for each. The places are those of the drawing on
the page. Visio does not run on a Mac; other kinds of diagram stay pictures in the document.

**Export → Planning as Project…** writes the planning as a Microsoft Project XML file: phases as summary tasks,
tasks with their dates, milestones and what follows what. It opens in Microsoft Project on Windows; Planner does
not read it. A planning that excludes weekends gets a calendar of working days, one that does not counts every
day. A line that cannot be read stops the export and is named.

## Not in this version

PDF and Outlook, working on one document from several Macs, a bot that joins a Teams call, names between
square brackets in a presentation, and editing the text by hand in the app (use the chat, or Word or PowerPoint
afterwards).
