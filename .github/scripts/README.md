# VM test helpers

`qmp.py` drives the running guest's QEMU monitor (screendump, click, reset), and
`qga.py` runs a command in the guest over the QEMU guest agent. The `vmtest` job
in `build.yml` uses them to capture the desktop and to stop the installer before
the login screen appears.
