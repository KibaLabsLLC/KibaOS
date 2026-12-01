# kibaos-kai

Gummi, the KibaOS voice assistant, as part of the KibaDE shell. Gummi is the
KibaOS mascot's name, and the blue raccoon in `assets/gummi.png` is what the
shell draws.

Gummi is a local, offline assistant: say "Hey Gummi", then ask. llama.cpp
answers, whisper.cpp listens and Piper speaks. The daemon and the engine are
here; the card that draws the answer is still to be built in the shell (see
`agent-context/lumen-and-kibade.md` for exactly what it needs).

| Part | What |
|------|------|
| `kibavoiced` (`src/kibavoiced.cpp`) | Headless daemon (Qt Core + DBus). Owns the microphone, the wake phrase, the model and the voice, and owns `org.kibaos.Kiba` on the session bus. |
| `org.kibaos.Kiba1.xml` | The D-Bus contract between the daemon and the shell. |
| `kibavoice` (`src/kibavoice.cpp`) | The engine CLI (llama.cpp, whisper-cli, Piper, memory, web search, your accounts). The daemon runs it as a child process. |
| `src/audio.cpp` | Always-on microphone capture: wake segments, request segments, and letting go of the mic while another app records. |
| `src/wake.h` | Loose "Hey Gummi" matching on whisper output (gummy, gumi, gombi all count). |
| `src/backend.cpp` | Thin wrapper around the `kibavoice` CLI; argv vectors, never a shell. |
| `assets/gummi.png` | The mascot art, installed to `/usr/share/kibaos/gummi.png` for the shell to draw. |

The sources are the kAI project, ported: the name, the wake phrase and the
persona are Gummi's, and kAI's floating Qt window is gone because the shell
draws that card now.

## How it fits

    mic -> kibavoiced -(org.kibaos.Kiba1)-> Ash: status icon + card
                |
                +-> kibavoice (llama.cpp / whisper-cli / Piper)

The daemon is bus-activatable (`org.kibaos.Kiba.service`), so Ash asking for
its state at login is what starts it. The icon appears while the daemon runs.
The card opens by itself, without taking focus, when "Hey Gummi" is heard and
tucks away a few seconds after the answer. Clicking the icon opens it and keeps
it open. Clicking the mascot talks (idle) or stops (speaking).

`Level` is streamed only while the card is visible, so an idle desktop carries
no audio-level traffic.

## Build

    cmake -S . -B build -G Ninja -DKIBAVOICE_ENGINE=OFF    # daemon only
    cmake --build build

`-DKIBAVOICE_ENGINE=ON` also builds `kibavoice` and `whisper-cli`; their CMake
fetches llama.cpp and whisper.cpp, so it needs network access. The package
(`PKGBUILD`) builds the daemon only and depends on a `kibavoice` package.

## Try the daemon without the shell

    kibavoiced &
    gdbus call --session --dest org.kibaos.Kiba --object-path /org/kibaos/Kiba \
      --method org.kibaos.Kiba1.Ask "what time is it"
    gdbus monitor --session --dest org.kibaos.Kiba
    kibavoiced --quit

First run downloads the models (~1 GB) into `~/.local/share/kibavoice`.
`KIBAVOICE_FETCH=0` turns that off, so the daemon reports `setup` and waits.

## Licence

kAI is GPL-3.0-or-later (see `LICENSE`), and this port is derived from it.
The rest of KibaDE is BSD-3-Clause; the patch adds only new files and wiring.
