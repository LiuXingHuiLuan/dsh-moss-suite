# NOTICE

## What this repository contains

Only original glue code: a DSH plugin that wraps a ComfyUI workflow graph
written in PowerShell, plus documentation. It is a client — it talks to a
ComfyUI server over its HTTP API on `127.0.0.1`.

## What this repository does NOT contain

- **No model weights.** MOSS-Image DiT weights, the text encoder, the VAE, the
  DMD / edit / tile / colour-depth adapters and any community LoRA are NOT part
  of this repository and are NOT redistributed under the MIT license above.
  Download them from their official release channels and comply with the
  license each of them ships with.
- **No ComfyUI code.** ComfyUI is licensed GPL-3.0. This repository contains no
  ComfyUI source, no vendored copies and no compiled binaries; it only sends
  HTTP requests to a running instance at `http://127.0.0.1:8188`. Running the
  two side by side over a network API does not make this repository a
  derivative work of ComfyUI, but do not copy ComfyUI sources into it.
- **No generated images**, except the JSON examples under `examples/`, which
  are text files.

## Third-party names

MOSS, MOSS-Image, Qwen, ComfyUI and DeepSeek Harness are trademarks or project
names of their respective owners. They are used here only to describe
interoperability. This project is not affiliated with, endorsed by, or
sponsored by any of them.

## User content

Prompts, reference images, layout files and generated images stay on the
machine that runs the plugin. Nothing is uploaded anywhere by this code; the
only network calls it makes are to `127.0.0.1` (or whatever `COMFY_ROOT` /
port you configure). You are responsible for the content you generate and for
the rights attached to any reference image you feed into `moss_edit`.
