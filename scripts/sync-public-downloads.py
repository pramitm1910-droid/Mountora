"""Prepare reviewed download-link edits from a release in the official repository."""
from argparse import ArgumentParser
import hashlib
from html import escape
import json
from pathlib import Path
import re
import subprocess
import tempfile

REPO = "pramitm1910-droid/Mountora"
WEB = "https://github.com/" + REPO
API = "https://api.github.com/repos/" + REPO + "/releases/"
KEY_FINGERPRINT = "089512e5e5a90f8274805ec03504476d625c2aa9b7043512b2fb1ee0b2bf6b89"
FILES = ("Mountora-Beta-Installer.zip", "Mountora-source.zip", "FINAL-SHA256SUMS",
         "Mountora-update.json", "Mountora-update.sig", "Mountora-update-public.raw")
TAG = re.compile(r"v([0-9]{1,9})\.([0-9]{1,9})\.([0-9]{1,9})-beta\.([1-9][0-9]{0,8})")
BLOCK = re.compile(r"(?<=<!-- mountora-beta:start -->).*?(?=<!-- mountora-beta:end -->)", re.S)


def order(tag):
    match = TAG.fullmatch(tag)
    return tuple(map(int, match.groups())) if match else None


def replace_block(path, replacement):
    current = path.read_text()
    result, count = BLOCK.subn(lambda _: "\n" + replacement.rstrip() + "\n", current)
    if count != 1:
        raise ValueError(f"Expected one beta section in {path.name}")
    path.write_text(result)


def assets_for(release):
    tag = release["tag_name"]
    base = WEB + "/releases/download/" + tag + "/"
    if not order(tag) or release.get("draft") is not False or release.get("prerelease") is not True:
        return {}
    if release.get("url") != API + str(release["id"]):
        return {}
    inventory = {}
    for asset in release["assets"]:
        name = asset["name"]
        if name not in FILES:
            continue
        if name in inventory or asset["browser_download_url"] != base + name or asset["state"] != "uploaded":
            return {}
        inventory[name] = asset
    return inventory if set(inventory) == set(FILES) else {}


def authenticate(release, assets, metadata_dir):
    with tempfile.TemporaryDirectory(prefix="mountora-link-sync-") as folder:
        root = Path(folder)
        for name, limit in zip(FILES[2:], (16384, 16384, 64, 32)):
            target = root / name
            if metadata_dir is None:
                subprocess.run(["/usr/bin/curl", "--fail", "--silent", "--show-error", "--location",
                                "--proto", "=https", "--proto-redir", "=https", "--max-time", "30",
                                "--max-filesize", str(limit), assets[name]["browser_download_url"],
                                "--output", str(target)], check=True)
            else:
                target.write_bytes((metadata_dir / name).read_bytes())
            data = target.read_bytes()
            asset = assets[name]
            if not 0 < len(data) <= limit or len(data) != asset["size"] or (
                "sha256:" + hashlib.sha256(data).hexdigest() != asset["digest"]
            ):
                raise ValueError(f"Metadata bytes differ from release asset {name}")
        key = root / FILES[5]
        if hashlib.sha256(key.read_bytes()).hexdigest() != KEY_FINGERPRINT:
            raise ValueError("Untrusted release key")
        manifest = root / FILES[3]
        subprocess.run(["/usr/bin/swift", "scripts/mountora-update-sign.swift", "verify",
                        str(key), str(manifest), str(root / FILES[4])], check=True, stdout=subprocess.DEVNULL)
        signed = json.loads(manifest.read_bytes())
        installer = assets[FILES[0]]
        digest = signed.get("sha256", "")
        version = signed.get("version", "")
        build = signed.get("build", "")
        if (signed.get("schema") != 1 or signed.get("repository") != REPO
                or signed.get("releaseID") != release["id"] or signed.get("tag") != release["tag_name"]
                or signed.get("channel") != "beta" or signed.get("architecture") != "arm64"
                or signed.get("minimumMacOSMajor") != 26
                or signed.get("assetID") != installer["id"] or signed.get("asset") != FILES[0]
                or signed.get("size") != installer["size"] or installer["digest"] != "sha256:" + digest
                or not re.fullmatch(r"[a-f0-9]{64}", digest)
                or not re.fullmatch(r"[0-9]{1,9}(?:\.[0-9]{1,9}){2}", version)
                or not re.fullmatch(r"[1-9][0-9]{0,8}", build)):
            raise ValueError("Signed metadata does not match the release")
        if f"{digest}  {FILES[0]}" not in (root / FILES[2]).read_text().splitlines():
            raise ValueError("Installer checksum is absent")
        source = assets[FILES[1]]
        source_checksum = source["digest"].removeprefix("sha256:")
        if f"{source_checksum}  {FILES[1]}" not in (root / FILES[2]).read_text().splitlines():
            raise ValueError("Source checksum is absent")
        return version, build, digest


def render(readme, site, tag, value):
    installer, source, sums = (WEB + f"/releases/download/{tag}/{name}" for name in FILES[:3])
    notes = WEB + "/releases/tag/" + tag
    marker = f"<!-- mountora-managed-tag:{tag} -->"
    if value is None:
        replace_block(readme, marker + "\n**Beta downloads are paused.** [Release history](" + WEB + "/releases)")
        replace_block(site / "index.html", '<div><h3>Beta</h3><p>Download temporarily unavailable.</p></div>')
        replace_block(site / "guide.html", '<li>Beta downloads are paused. Wait for a verified installer to be available.</li>')
    else:
        version, build, digest = value
        label = f"Mountora {version} (build {build})"
        replace_block(readme, f"""{marker}
[![Download Mountora Beta](https://img.shields.io/badge/Download-Mountora%20Beta-cc3928?style=for-the-badge&logo=apple)]({installer})

**{label}** · [Installer ZIP]({installer}) · [Source ZIP]({source}) · [SHA-256 checksums]({sums}) · [Beta release notes]({notes})
[![Release {tag}](https://img.shields.io/badge/release-{tag.replace("-", "--")}-blue)]({notes})""")
        replace_block(site / "index.html", f"""            <div><h3>Beta</h3><p>{escape(label)} · <a href="{notes}">Release notes</a> · <a href="{sums}">SHA-256 checksums</a></p></div>
            <a class="button secondary release-link beta-download" data-download="beta" href="{installer}">Download Beta installer</a>
            <p class="beta-compatibility">Building Mountora? <a href="{source}">Download source ZIP</a>.</p>""")
        replace_block(site / "guide.html", f"""            <li>Download the <a href="{installer}">installer ZIP</a> and <a href="{sums}">FINAL-SHA256SUMS</a>. Run <code>shasum -a 256 Mountora-Beta-Installer.zip</code> in the download folder. The expected digest is <code style="overflow-wrap:anywhere">{digest}</code>. Stop if verification fails.</li>""")
    index = site / "index.html"
    index.write_text(re.sub(r'data-release-beta="[^"]*"', f'data-release-beta="{tag if value else ""}"', index.read_text()))


def main():
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("event", type=Path)
    parser.add_argument("readme", type=Path)
    parser.add_argument("site", type=Path)
    parser.add_argument("--metadata-dir", type=Path, help="Use previously downloaded metadata instead of the network")
    args = parser.parse_args()
    event = json.loads(args.event.read_bytes())
    release = event["release"]
    tag = release["tag_name"]
    match = re.search(r"<!-- mountora-managed-tag:([^ ]+) -->", args.readme.read_text())
    if not match:
        raise ValueError("README does not identify the managed beta")
    current = match[1]
    current_order = order(current)
    if current_order is None:
        raise ValueError("Invalid managed beta tag")
    if not order(tag) or order(tag) < current_order:
        return
    action = event["action"]
    if action in ("deleted", "unpublished"):
        if tag == current:
            render(args.readme, args.site, tag, None)
        return
    if action == "edited" and tag != current:
        return
    if action not in ("published", "edited"):
        return
    inventory = assets_for(release)
    if not inventory:
        if action == "edited" and tag == current:
            render(args.readme, args.site, tag, None)
        return
    render(args.readme, args.site, tag, authenticate(release, inventory, args.metadata_dir))


if __name__ == "__main__":
    main()
