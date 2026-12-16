# Zero-Cost Launch Materials

Private draft. PortPlover is provisional owner-review wording. Keep this draft out of the live site and existing bundles. Public downloads remain disabled.

## Holding-page copy

**Headline** Browse Android storage in Finder

**Description** A Mac utility in development for browsing folders and checking device storage over USB. The private beta is under hardware and installation review.

**Status** Public downloads are paused.

## Draft positioning for an approved launch

**Working name** PortPlover

**One sentence** Browse Android folders from Finder and check available device storage with a direct USB connection.

**Release-note summary** The candidate focuses on predictable folder browsing, clear storage reporting, and controlled session recovery. The read-only acceptance build verifies metadata and native eject. Release notes will list only the hardware and macOS combinations verified for that exact release.

**FAQ** The private test installer is for Apple silicon and macOS 26 or later. It bundles its Python runtime. The current installer is ad hoc signed and unnotarized. USB compatibility and storage details depend on the device, connection mode, and release.

## Volunteer invitation draft

“Could you run one private, no-device install check on an Apple-silicon Mac with macOS 26 or later? It covers checksum verification, first launch, legal information and rollback. Please leave Android phones unplugged and send only a short redacted checklist. The installer is ad hoc signed and unnotarized. Keep your normal security settings.”

Use a direct invitation only after the owner approves the tester and exact artifact. Use the existing GitHub Pages site, a project release note and the owner's existing channels if publication is later approved. Use synthetic demo filenames and a fabricated device label in illustrations. Reserve any speed, capacity, hardware and Finder stability claims for the exact scope of completed tests.

## Draft README and release record

**Title** PortPlover – Android folders in macOS Finder

PortPlover connects an Android device to an Apple-silicon Mac over USB. Open the mounted storage in Finder to browse folders and view available space. The beta is free. The Mac handles routine file operations locally through a password-protected loopback service. Volunteer beta coverage will list the exact devices and macOS builds checked.

**Download status** Private acceptance only. Once approved, provide the ZIP and SHA-256 together. The current beta requires Apple silicon and macOS 26 or later. It includes Python and is ad hoc signed and unnotarized. Read the [install and rollback check](CLEAN-MACHINE-CHECKLIST.md), the [backup notice](DATA-SAFETY.md) and [privacy](PRIVACY.md) before testing.

**Troubleshooting copy** Check the ZIP digest. If macOS blocks launch, record the prompt and follow the documented app-specific approval path only if permitted. Keep system security protections enabled. For device detection after the hardware gate, use a data-capable USB cable and choose File Transfer on an unlocked supported device. For an incomplete listing, leave the originals in place and record whether a cold revisit and a repeat listing differ. Eject in Finder before unplugging. Keep backups and report issues using only redacted details. The ordinary application ceiling remains 4,294,967,282 bytes per upload for an unverified device. Device capacity and behavior can impose lower practical limits.

**Release notes** List exact Mac and Android builds, install/quarantine results, read-only Finder and storage findings, and any separately verified transfer. Explain the versioned safety acknowledgment and bundled runtime. Include tested rollback, known limitations and checksums. Keep the experimental synthetic transfer figures out of public capability copy.

## Private website and discoverability draft

| Surface | Draft |
| --- | --- |
| SEO title and description | **PortPlover – Browse Android storage in Finder**. A free macOS utility for browsing Android folders over USB. See supported systems, installation instructions and beta availability. |
| Canonical and sitemap | When the approved host and public path are known, add a self-referencing canonical URL and an HTTPS sitemap with stable home, guide, release and legal URLs. Include only public canonical pages that return 200. Keep review drafts and artifact directories out. |
| Social preview | Use the approved mark, full compound name and synthetic Finder view. Suggested alt text **Android folders shown in macOS Finder**. Check cropping and legibility on light and dark surfaces. No real phone labels, filenames or screenshots. |
| Discovery | After publication approval, validate metadata and links in the existing Pages deployment. Submit the sitemap to free Google Search Console and Bing Webmaster Tools only with an approved verified account. Search the joined name, spaced variant and Android-to-Finder description to monitor collisions. |

## Community drafts for owner review

- **Product Hunt** “PortPlover is a free Mac utility for browsing Android storage through Finder over USB. The first volunteer beta focuses on folder browsing, storage reporting and clean eject. Tell us which setup you tested and where Finder behaved unexpectedly.”
- **Reddit** “I’m building a free Android-to-Finder utility for Apple-silicon Macs. I’m looking for testing feedback on folder listings and installation. I’m the developer. I’ll share the supported setup, package verification and known limits if the community allows beta posts.”
- **Hacker News** “Show HN: PortPlover – Browse Android storage from Finder over USB.” Describe the loopback WebDAV and native USB approach in two sentences and include install, security and license links only when available.
- **AlternativeTo** “Free macOS utility for accessing exposed Android storage over USB with Finder.” Provide the approved license, verified platform, screenshots, release page and limited-device caveat.
- **LinkedIn** “I’m preparing a free, independent macOS beta for browsing Android storage in Finder. The opening round will focus on clean installation, folder browsing and safe eject. I’m sharing the test results and known limitations before broadening availability.”

Use the platform’s developer-disclosure and posting rules when publication is approved. Existing project channels and community listings require no paid promotion.

## Demo and volunteer report

1. Record a synthetic folder listing after the offline metadata smoke test. Use fabricated folder names and note that this is a mock. Hide unrelated Finder windows, device labels and personal paths.
2. Demonstrate available capacity, Get Info and native eject with the same mock. Replace these shots with physical footage only after the exact workflow passes the separately authorized session.
3. Keep the approved checksum, support route and verified compatibility on the final card. Defer any transfer scenes or performance claims until exact relevant results exist.
4. Ask volunteers for the macOS build, Apple-silicon model family, digest/launch outcome and checklist verdicts. Use a synthetic file or folder for any reproduction. Receive reports privately after validating the monitored route. Exclude account names, machine serials, file lists, screenshots containing originals and raw macOS logs. Delete ordinary feedback per the approved retention rule after closure.
