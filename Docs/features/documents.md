# Documents: draft a document from your own template

**Documents** in the navigation column is for writing a document from a template, from a project initiation
document to a memo for the management team. You upload the empty template once, the app keeps it, and three
agents on your local chat model fill it in from what you tell them.

Everything stays on this Mac: the templates, the documents, the model and the pictures.

## Templates

Add a Word template (`.docx` or `.dotx`) with **Add template…** or by dropping it on the page. The app keeps
the empty template in `Application Support/<app>/DocumentStudio/Templates` and reads what it asks for:

| In the template | What the app makes of it |
| --- | --- |
| A heading (style Heading 1 to 3) | A section the agents write |
| Text between square brackets under a heading, over one or more paragraphs | The guidance of that section. It tells the agents what belongs there, and what they write replaces it |
| A short name between square brackets elsewhere, such as `[Naam project]` | A field. Its value is filled in everywhere the name stands, also in headers and footers |
| A table | A form table. The agents fill its empty cells. A cell that holds text in the template is a label of the form and stays as it is |
| No headings at all | A house style: the agents add the sections themselves |

**Delete template** removes it from the library. A document keeps its own copy of its template, so documents
you already made stay whole.

PowerPoint templates are not read yet.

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

## Not in this version

Speaking, listening along with a meeting, PowerPoint templates, Excel templates, working on one document from
several Macs, and editing the text by hand in the app (use the chat, or Word afterwards).
