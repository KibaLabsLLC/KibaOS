# Guides for particular computers

Most computers install KibaOS with nothing more than the steps in
[Install KibaOS](../README.md). These guides are for the ones that need a note
of their own: what works on that machine, what does not, and what to do about
it.

| Guide | For |
| --- | --- |
| [build-from-source.md](build-from-source.md) | Building the image on your own hardware, including a Windows host that needs a second drive |
| [hardening.md](hardening.md) | SELinux, firewall, stock kernel, crash reporting, and A/B boot design and verification limits |
| [verified-boot.md](verified-boot.md) | Design for Btrfs dm-verity verified boot, immutable root, signed updates, and recovery |
| [macbook-air-2011.md](macbook-air-2011.md) | The 11-inch MacBook Air from mid 2011, model MacBookAir4,1, Apple model A1370 |

Each guide says where its facts come from, and it marks anything we have not yet
checked on the real machine as not checked. A guide that is honest about the
gaps is more useful than one that reads as complete.
