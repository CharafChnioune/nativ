# Automatic speaker names

A fork feature. Meeting recordings get real names for their speakers without manual
labelling wherever the evidence allows it, and the voices are remembered so the same
people are recognised later, also in in-person recordings. The diarization and
voice-matching models are unchanged; this feature feeds them names.

## Where names come from

| Source | Gives | Needs |
|---|---|---|
| Microphone vs system audio | which voice is you; in a one-to-one call also the other person | nothing extra |
| Meeting window (Accessibility) | participant list, who is marked as speaking | the setting below + Accessibility |
| The meeting app's live captions | a name with every sentence, matched to the transcript by text | same; captions must be visible |
| Meeting window on screen | name labels on tiles, the highlighted tile | the setting below + Screen Recording |
| Calendar | recording title, invitees; a one-to-one event names the other person | the setting below + Calendar |
| Known voices | recognition in any recording | nothing (upstream voice profiles) |
| "Who was there?" | matches remaining voices within the people you select | one click per person |
| The conversation | "Hi, I'm Mark", "thanks, Sarah" | a local language model; suggestions only |

Readers exist for Microsoft Teams (web and desktop app share one page) and Google
Meet. Everything else (Zoom, Webex, Slack, WhatsApp and so on) uses the screen
fallback plus the sources that need no reader. Meeting windows differ per version and
language: no reader has been confirmed against every variant. A reader that does not
recognise a window reports less; it does not guess.

## What is applied automatically

A name is applied without asking when the evidence is strong: the meeting marked one
name for at least six seconds and three quarters of the time a voice spoke, or captions
matched at least twenty words over two lines, or two independent sources agree, or the
voice is the only one on your microphone. Everything weaker becomes a suggestion in the
recording's **Review** popover. Thresholds live in `MeetingSpeakerFusion.Options` and
`MeetingSpeakerNamer.Options`; they are first values, not calibrated.

Display names are typed by participants, so a name alone is never enough to attach a
voice to someone already in your library:

- a profile with a known voice is only linked when the new voice sounds plausibly like it;
- a profile without a voice that other recordings use needs your confirmation;
- when the voice matcher says A and the meeting says B, the voice link stays and you choose;
- the owner's name comes from this Mac (the "Your name" field, else the account name),
  never from a label in the meeting window;
- rooms and shared devices ("Boardroom 3") never become a person.

Every automatic name can be undone from the same popover; an undone name is not proposed
for that voice again.

## Settings

Audio › Record Audio › **Speaker names**. Reading the meeting window and looking at the
screen are off until you switch them on; switching on asks macOS for the permission. A
recording never triggers a permission prompt by itself.

## What is stored

Next to each recording, `<recording>.meeting.json`: app name, window title, web host
(never the full address: meeting links contain join codes), calendar title and invitee
names, participant names, speaking moments, caption lines, a loudness value per quarter
second for microphone and system audio, and the log used for undo. It is deleted with
the recording, or earlier with **Forget meeting details**. Pictures of the screen and
accessibility trees are never stored. Nothing leaves the Mac.

Voice samples are stored by the upstream voice-profile feature, one per profile. Turn
off **Remember voices** to stop this feature from adding samples.

## Correcting a reader

Developer › **Meeting window** saves what Nativ can read of the frontmost window as
JSON (optionally with all letters masked). Such a file dropped into
`Tests/Fixtures/MeetingObservation/` is a test fixture for the parsers in
`MeetingProviders.swift`.

`Tests/Fixtures/MeetingObservation/simulator/` contains a stand-in meeting page for
end-to-end runs without a real call; see the comment at the top of `index.html`.

## Limits

- Only the active tab of a browser window can be read.
- Reading a browser's page content switches on its accessibility support while the
  recording runs, which costs that browser some CPU. Nativ switches it off afterwards.
- A local build that is ad-hoc signed loses its macOS permissions with every rebuild.
- Reprocessing recordings in bulk applies labels; link and rename steps then appear in
  the Review popover.
- No live transcript with speaker names yet.
