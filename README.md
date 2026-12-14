<p align="center">
  <img src="https://raw.githubusercontent.com/KibaLabsLLC/KibaOS/main/assets/system/929285759_1692821735680213_872810903170339436_n.webp" alt="KibaOS" width="800" />
</p>
<p align="center">
  <strong>A ready-to-use desktop from Kiba Labs, LLC.</strong>
  <br />
  Simple to install. Simple to use. Built for people switching to simple.
</p>
<p align="center">
  <a href="https://sourceforge.net/projects/kibaos/files/latest/download">
    <img src="https://a.fsdn.com/con/app/sf-download-button" alt="Download KibaOS" />
  </a>
</p>
<p align="center">
  <a href="https://sourceforge.net/projects/kibaos/">
    <img src="https://img.shields.io/sourceforge/dt/kibaos?style=for-the-badge&color=orange&logo=sourceforge&logoColor=white" alt="Downloads" />
  </a>
</p>
<p align="center">
  <a href="https://kibaos.com">Website</a> ·
  <a href="https://github.com/KibaLabsLLC/KibaOS">GitHub</a> ·
  <a href="https://fluxer.gg/KhLuVJHg">Fluxer</a> ·
  <a href="https://discord.gg/25v2C5mvuv">Discord</a> ·
  <a href="https://matrix.to/#/#kibalabs:matrix.org">Matrix</a>
</p>

# KibaOS

**Contents**

- [Meet KibaOS](#meet-kibaos)
- [The desktop](#the-desktop)
- [What is included](#what-is-included)
- [What you need](#what-you-need)
- [Try it before you install it](#try-it-before-you-install-it)
- [Get KibaOS](#get-kibaos)
- [Install KibaOS](#install-kibaos)
- [Tips](#tips)
- [Get help](#get-help)
- [Support KibaOS](#support-kibaos)
- [License](#license)
- [For developers and contributors](#for-developers-and-contributors)

## Meet KibaOS

KibaOS is a friendly operating system for your computer. It is designed to be
simple, consistent, and pleasant to use.

Everyday computing should feel effortless. KibaOS gives you a tidy desktop, the
apps you need, and a look that stays the same everywhere.

Developed and maintained by [Kiba Labs, LLC](https://kibaos.com).

## The desktop

<p align="center">
  <img width="1000" alt="The KibaOS desktop" src="https://raw.githubusercontent.com/KibaLabsLLC/KibaOS/main/assets/screenshots/desktop.png">
</p>

A clean, familiar desktop that is easy to find your way around.

## What is included

- **KibaDE** — a simple, easy-to-use desktop.
- **Everyday apps** — the tools you need, ready to go the moment you turn it on.
- **One design** — the same look and feel throughout.
- **A way back** — the desktop can save a copy of the system before an update.
  If the update causes a problem, start from that copy again.

## What you need

| What | What you need |
| --- | --- |
| Computer | A PC with a 64-bit Intel or AMD processor |
| Startup | UEFI, the modern way a PC starts |
| Disk space | At least 16 GiB free |
| Memory | About 4 GB. On a computer with less, the installer shows text, not windows |
| Screen | Any monitor that works with your computer |

An Intel Mac works too. The [2011 11-inch MacBook Air
guide](docs/macbook-air-2011.md) says what that machine needs, and it is the
place to look before a Mac does something the table above does not describe.

## Try it before you install it

The KibaOS download is a live system. Start your computer from the USB drive and
you get the full desktop, without touching your disk. Nothing is saved, and
nothing is installed until you choose to install.

> [!TIP]
> Back up your files before you install. The installer erases the disk you pick
> when you choose the **Erase** option.

## Get KibaOS

<p align="center">
  <a href="https://sourceforge.net/projects/kibaos/files/latest/download">
    <img src="https://a.fsdn.com/con/app/sf-download-button" alt="Download KibaOS" />
  </a>
</p>

All releases are on [SourceForge](https://sourceforge.net/projects/kibaos/).

## Install KibaOS

1. Download the latest file and write it to a USB drive.
2. Start your computer from the USB drive. On an Intel Mac, hold **Option** while
   it starts and choose **EFI Boot**.
3. Try the desktop. When you are ready, open the installer.
4. Answer the questions: language, keyboard, disk, account, and options.
5. Wait for the install to finish. The screen tells you what it does at each step.
6. Take out the USB drive, then restart.

> [!TIP]
> Your sign-in password is not your disk password. If you turned on disk
> protection, the long password for the disk is asked for first, before the
> sign-in screen.

Each question on the installer screen has a short explanation under it. Read
that line before you answer.

> [!NOTE]
> On a Mac, the first start after the install may go back to macOS. Hold
> **Option** again, choose **EFI Boot**, and hold **Ctrl** while you choose it to
> make it the one the Mac starts by itself.

## Tips

### Before you install

- **Test the keyboard layout first.** The installer lets you try the layout
  before you set a password.
- **Write the file, do not copy it.** Use a tool that writes a disk image to a
  USB drive.
- **Check Secure Boot.** Secure Boot is a check the computer makes before it
  starts. The installer tells you what it finds before it erases the disk. If
  there is no KibaOS key, turn Secure Boot off before you restart.
- **Have your network ready.** The installer can use the network to get the
  files it needs.

### During the install

- **Pick Erase for a clean start.** It gives KibaOS the whole disk.
  **Alongside** keeps what is already there and uses free space only. It never
  shrinks an existing part of the disk to make room.
- **Keep the default disk format if you want a way back.** The default, Btrfs,
  can save a copy of the whole system. The other choices, ext4 and xfs, cannot.
- **Protect the whole disk if you travel.** This covers the whole system, not
  one folder. If you forget the long password, the files cannot be recovered.
- **Choose Hibernate only if you want it.** A file for sleep can be added later,
  so you can decide this after the install.
- **Add extra apps now.** You can ask for a web browser (Helium), a code editor
  (VS Code), Android apps (Waydroid), and tools for programmers.

### After the first start

- **The first start is slower.** The system sets itself up once. Later starts
  are faster.
- **The startup menu has a way back.** If an update goes wrong, start the
  system from the saved copy. It changes nothing on the way, so you can undo it.
- **Save a copy before updates.** In the installer, choose to keep a copy of the
  system from just before each change. The last three are kept.
- **Pick a wallpaper and the colours follow.** **Automatic** picks one that
  changes with the time of day.
- **Let the screen size work itself out.** **Automatic** sets the size of things
  for each monitor. You can change it later in Settings.
- **Pick your computer name with care.** Other devices see this name. Letters,
  digits and hyphens only.
- **Pick your username with care.** You cannot change it later. A new account is
  the only way to change it.

## Get help

- [Support](SUPPORT.md) — how to get help, and the
  [guides](docs/README.md) for a particular computer.
- [GitHub Issues](https://github.com/KibaLabsLLC/KibaOS/issues) — report a bug or
  ask for a change. Search first, and add your hardware and whether you were in
  the live session or an installed system.
- [Security](SECURITY.md) — report a security problem in private, not in a
  public issue.
- [Accessibility](ACCESSIBILITY.md) — what KibaOS aims for, and how to report a
  barrier.
- [Wiki](https://github.com/KibaLabsLLC/KibaOS/wiki) — notes and guides.
- Community chat: [Fluxer](https://fluxer.gg/KhLuVJHg),
  [Discord](https://discord.gg/25v2C5mvuv),
  [Matrix](https://matrix.to/#/#kibalabs:matrix.org).

When you report a problem, a screenshot or a short recording helps a lot. Say
what you did, what you expected, and what happened instead.

## Support KibaOS

<p align="center">
  <a href="https://github.com/sponsors/KibaLabsLLC">
    <img src="https://img.shields.io/badge/Sponsor-Kiba_Labs-ea4aaa?style=for-the-badge&logo=githubsponsors&logoColor=white" alt="Sponsor Kiba Labs" />
  </a>
</p>

You can also help without money: try a new release, report what breaks, and
improve the documentation.

## License

KibaOS is free software, released under the GNU General Public License v3.0
(GPL-3.0). Some included apps have their own licenses. See [LICENSE](LICENSE).

## For developers and contributors

- [CONTRIBUTING.md](CONTRIBUTING.md) — how to build, test, and send a change.
- [AGENTS.md](AGENTS.md) and `agent-context/` — the architecture notes for
  coding agents.
- [CITATION.cff](CITATION.cff) — how to cite KibaOS.

KibaOS is built on Arch Linux. The part that draws the desktop and the windows
is [Lumen](https://github.com/KibaLabsLLC/Lumen), made from Chromium's Ash shell
without the browser inside it.

<p align="center">
  <strong>KibaOS</strong>
  <br />
  A Kiba Labs, LLC project.
  <br />
  Built on Arch.
  <br />
  <a href="https://kibaos.com">Website</a> ·
  <a href="https://sourceforge.net/projects/kibaos/">Downloads</a> ·
  <a href="https://github.com/KibaLabsLLC/KibaOS/wiki">Wiki</a>
</p>
