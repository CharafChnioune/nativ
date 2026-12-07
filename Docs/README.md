# Nativ documentation

Reference documentation for Nativ — a native macOS workspace for running AI models
locally on Apple silicon. Each feature page explains what the feature is, how it
works, how it is configured, and where its data and settings live.

For running Nativ, building from source, and the project layout, see the
[repository README](../README.md).

## Features

| Page | Covers |
|---|---|
| [Chat](features/chat.md) | Conversations, sessions, multiple windows, model and tool consent, image generation, and the artifacts gallery. |
| [Models](features/models.md) | Model discovery, downloads, capabilities, per-model configuration, speculative decoding, and how the server loads a model. |
| [Voice](features/voice.md) | Voice dictation, global shortcuts, hands-free and push-to-talk capture, transcription, and permissions. |
| [Scheduled](features/routines.md) | Saved prompts that run on a schedule with task-specific capabilities. |
| [Integrations](features/integrations.md) | Serving local models over OpenAI- and Anthropic-compatible APIs, MCP host usage, and per-tool coding-agent and editor setup. |
| [Developer](features/developer.md) | Server host and port, local API endpoints, logs, performance analytics, and the system monitor. |
| [Knowledge](features/knowledge.md) | Search in your own files from a chat: large attachments, scanned PDFs, audio and video, and libraries of files, folders, web pages and recordings. |
| [Live Translate](features/live-translation.md) | Interpreting a conversation between two people with an omni model: speech in, speech and captions out. |
| [Music](features/music.md) | Music generation: the provider catalog, runtimes, jobs and playback. |
| [Video](features/video.md) | Video generation on the same generation service: providers, inputs, jobs and validation. |
| [Automatic speaker names](features/meeting-speaker-names.md) | Where meeting recordings get the names of their speakers from, and how voices are remembered. |
| [Meeting actions](features/meeting-actions.md) | The action and decision list that follows a series of meetings. |
| [Cluster](features/cluster.md) | One chat model split across several Macs over Tailscale. |
| [System history](features/system-history.md) | The local, bounded history of hardware readings for troubleshooting. |

## Extending Nativ

| Page | Covers |
|---|---|
| [Extensions](extending/extensions.md) | The extension package format, manifest, lifecycle, permissions, and adding a first-party extension. |
| [Kits](extending/kits.md) | Authoring a Kit — a curated bundle of MCP servers, skills, and extensions. |
| [MCP catalog](extending/mcp-catalog.md) | Contributing a server to the built-in MCP list. |
