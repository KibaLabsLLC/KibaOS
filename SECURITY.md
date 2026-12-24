<p align="center">
  <img src="https://raw.githubusercontent.com/KibaLabsLLC/KibaOS/main/assets/system/929285759_1692821735680213_872810903170339436_n.webp" alt="KibaOS" width="800" />
</p>

# Security Policy

## Supported Versions

KibaOS is currently in active development. We support the latest release on the `main` branch.

## Reporting a Vulnerability

If you discover a security vulnerability within KibaOS, please report it by:

1. **Opening a private security advisory** on GitHub (preferred method)
2. **Contacting Kiba Labs, LLC** directly via the issues tracker for further instructions

We aim to:
- Acknowledge all reports within **48 hours**
- Provide a fix or mitigation plan as soon as possible
- Keep you updated on the progress

## Security Features

KibaOS includes several security measures by default:

- **Privacy-First Browser:** Chromium as default
- **Minimal Attack Surface:** Aggressive bloat removal reduces potential vulnerabilities
- **Secure Defaults:** Passwordless sudo is revoked after installation
- **Installed-system hardening:** SELinux policy loading, a default-drop nftables
  firewall, a custom kernel with DRM panic QR reporting, and systemd-bsod
- **Boot recovery:** Btrfs A/B snapshot slots with systemd-boot fallback
