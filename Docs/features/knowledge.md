# Knowledge

Knowledge lets a chat search the user's own files: attachments that are too large to send whole,
scanned PDFs, audio and video, and libraries of files, folders, web pages and recordings. It is a
fork feature; source lives in [`Sources/Nativ/Features/Knowledge/`](../../Sources/Nativ/Features/Knowledge/).

## In a chat

- **Small documents go as before.** A document that fits in the request is pasted exactly as the
  upstream app does, and a chat without large files sends the same request as before.
- **Large files are searched.** A document larger than fits in a request, a scanned PDF, an audio
  file or a video (up to 2 GB) is indexed for that chat. For every message the passages found for
  it are sent with the request, each with a label such as `[B3]` and its place in the file (page,
  slide, lines or time). They travel outside the saved conversation, so the prompt cache is kept.
- **Tools.** Models with tool calling also get `knowledge_search` (search again, optionally in one
  file or only pictures) and `knowledge_read` (read a page range, section or stretch of a
  recording in full). They are offered per request, only when the chat has something to search.
- **Sources.** The labels an answer names are stored with it and shown under it. Clicking one shows
  the passage or picture, with Open and Show in Finder (or Open in Browser for a web page).
- **Deleting a chat deletes its index.** A removed attachment leaves the index at the next message;
  a sweep at launch removes indexes of chats deleted while the app was closed.

A chat also searches the libraries it picks in the composer's library menu, plus the libraries of
its project.

## Libraries

The **Knowledge** page in the sidebar manages libraries.

- **Files and folders are linked, not copied.** A linked folder is followed with FSEvents: after
  five quiet seconds (at most a minute) new and changed files are read, moved files keep what was
  read from them, and deleted files are forgotten. When more than half of a folder vanishes at
  once and more than 20 files, nothing is removed: the files are marked as no longer found and stay
  searchable (an unplugged disk looks exactly like that). Hidden files, packages, generated
  folders (`node_modules`, `.git`, `build`, …), key and secret files, and iCloud files that are
  not downloaded are left out; at most the 5,000 newest files of a folder are indexed; documents up
  to 200 MB and media up to 4 GB. The disk root, the home folder and system folders are refused.
- **Web pages** are fetched by this Mac from public addresses only. Every redirect and the address
  the connection really went to are checked; pages are limited to 5 MB. Refresh Web Pages fetches
  them again.
- **Recordings** (off until switched on): meetings and voice notes with a transcript become a
  library with speaker names and times. Renamed speakers and deleted recordings follow.
  Dictations are never included.
- **Projects** can use libraries for all their chats (library menu → Use in Project).

## Reading files

| Kind | What is indexed |
|---|---|
| PDF, Word, PowerPoint, Excel, OpenDocument, EPUB, notebooks, text and code | Text per page, slide, sheet, cell or line range, through the app's document extractors |
| Scanned or text-poor PDF page | Text recognition on the page, and the page itself as a picture |
| Picture | The picture (as JPEG, so HEIC and RAW work), and recognised text |
| Audio | Speech in 5-minute pieces through a multilingual speech model, with times |
| Video | Speech as for audio, and frames every 10 seconds or more (at most 120, repeats skipped) |

Passages aim at 1,200 characters (at most 1,600), never cross a page, slide or section, repeat
the previous sentence, keep a table's header row, and carry a header (`file › place › speakers`)
that is searched but not shown.

## Search

Vector search scores every row. For collections of at least 1,024 vectors and requests for up
to 100 matches, it keeps only the best rows as it scans the scores. Ties keep their original
order. The [comparison](../development/inference/README.md) checks row IDs and exact score bits.
Existing indexes need no migration.

For Qwen3-VL image embeddings the processor reports a maximum pixel count in its size
settings. Knowledge counts that area once when reserving memory for each picture.
This fixes a rejected indexing request for the installed 8B model.

1. Word search (SQLite FTS5, accents ignored) and vector search run side by side.
2. A word match is added to the vector results only when the passage holds at least half of the
   question, weighted by how rare each word is. Fusing every word match cost 2 to 12 points on
   questions in sentences; this rule gains up to 2.5 points there and keeps 95–96 points on
   questions that are one rare word (a code or a name), where vectors alone score 20–29.
   When a text passage and a picture have the same fused score, the one matching more
   of the question by word weight comes first. This lets recognised words on a scan
   break a tie without promoting a weak match above a higher score.
3. A reranker, when installed, reads the best 20 again. A failing or slow reranker (15 s) leaves
   the fused order; a missing embedding model leaves word search only. Search never fails on a
   model or the server.
4. At most three passages per file come first, each with its neighbours from the same page.

## Models

The models are picked from what is installed
([`KnowledgeModelCatalog`](../../Sources/Nativ/Features/Knowledge/Engine/KnowledgeModelCatalog.swift));
the Knowledge page offers the missing ones as downloads.

| Role | Default | Why |
|---|---|---|
| Embedding | `mlx-community/Qwen3-VL-Embedding-2B-bf16` | Text and pictures in one space, so one model serves chats, libraries and Artifacts. |
| Reranker | `mlx-community/Qwen3-VL-Reranker-2B-bf16` | +4.7 points on Dutch questions, about 3 s per search. |
| Speech | `mlx-community/whisper-large-v3-turbo-asr-fp16` | Multilingual, with its tokenizer files, which the server's Whisper needs. English-only speech models are not used. |

Measured on this Mac (M-series, 128 GB) with SciFact in English and Dutch (2,000 passages,
300 questions; Dutch questions also against English passages) and 20 photos with 22 questions;
the numbers are nDCG@10 and live in
[`scripts/benchmarks/knowledge/m0-evidence.json`](../../scripts/benchmarks/knowledge/m0-evidence.json):

| Model | English | Dutch | Dutch → English | Photos | Passages per second | Memory |
|---|---|---|---|---|---|---|
| Qwen3-VL-Embedding-2B | 80.3 | 77.1 | 76.7 | 98.4 | 9.0 | 4.5 GB |
| Qwen3-VL-Embedding-8B | 84.3 | 81.5 | 82.6 | 97.2 | 1.8 | 15.8 GB |
| harrier-oss-v1-0.6b (text only) | 83.2 | 76.1 | 79.2 | – | 25.6 | 1.7 GB |
| Mistral Multimodal Embed (pictures only) | – | – | – | 100 | – | – |

With the 2B reranker the 2B model reaches 84.8 on Dutch questions, the same as the 8B model with
the reranker (85.5) and without it (84.8), at five times the indexing speed; the reranker adds
little to the 8B model and lowers it on Dutch questions about English text. The 8B text-only
models (Qwen3-Embedding, Octen, Nemotron) index as slowly as the 8B multimodal model and were not
measured further.

`scripts/benchmarks/knowledge/measure.py` reruns the measurement against a running server (see its
[README](../../scripts/benchmarks/knowledge/README.md)). `KnowledgeQualificationTests` runs real
files through a real server on request: a 60-page report, a scanned page, a photo, Dutch speech
and a video were each found as the first result, with searches taking 1.3 to 3.1 seconds
including reranking.

## Storage

```
<Application Support>/Knowledge/registry.sqlite                collections
<Application Support>/Knowledge/Collections/<id>/index.sqlite  sources, passages, vectors, word index
<Application Support>/Knowledge/Collections/<id>/media/*.jpg   page pictures, video frames, photos
```

A chat's collection carries the chat's ID. Vectors are stored at 1,024 dimensions as float16;
`secure_delete` overwrites removed text. Indexing pauses while a chat model is answering, waits
for a busy server, resumes after a restart and starts over when the embedding model changes.

## Runtime fix

mlx-vlm 0.8.3 to 0.8.6 keep the position ids of the last picture it embedded and applies them to the
texts embedded after it. A question asked after pictures were indexed was compared through a
distorted vector (Smart Search was affected too). The server overlay clears them before every
embedding call (`install_fresh_embedding_positions` in
[`nativ_server.py`](../../PythonDistribution/Overlay/nativ_server.py)); with the fix the server
reproduces the model card's scores.
