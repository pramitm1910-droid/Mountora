# Maintainer workflows

## Review and automation

Run `sh validation/public-ci.sh` and inspect CI on the PR. Workflow permissions default to read-only. CodeQL gets security-event write on its own job. Checkout does not persist credentials. Dependabot monitors pinned Actions. No task uses update keys, deployment tokens or private artwork. After the first hosted CI run, require its passing macOS check before merges. Keep publication manual and review app, installer, updater and notices together.

Check [CPython security releases](https://www.python.org/downloads/) and [SQLite releases](https://sqlite.org/changes.html) at each beta and when an advisory appears. See the [SBOM](../legal/SBOM.cdx.json). SQLite is bundled in the extension, while zlib is supplied by macOS on the tested system. Keep macOS current. CodeQL and local negative-case regressions are the no-cost sandboxed review path. Strix was not run. The existing deterministic checks require no agent API, key, paid account or live target.

Generate deterministic test inputs with `python3 validation/mountora-fixtures.py --help`. Compare existing local evidence with `python3 validation/mountora-compare.py --help`. Use a private directory and disposable fixtures. Physical tests require device-owner consent. Match negotiated speed, file size, direction and workload. Keep simulated and physical results separate.

## Release checklist

1. Verify the exact build and archive checksums. Review compatibility, limitations, license, notices, SBOM and online links. Keep the previous beta public while testing.
2. Reproduce the release from exported source and the reviewed public updater key. Run isolated upgrade and rollback, then normal Gatekeeper acceptance on a separate Mac or account.
3. Create an unpublished draft and stage the exact files. Save the draft API response and generate the manifest with `scripts/prepare-update-manifest.py`. It checks the GitHub release ID, installer asset ID, ZIP length and digest.
4. Prepare the metadata signature offline according to [UPDATE-SIGNING.md](UPDATE-SIGNING.md). Verify against the public key sealed into the app. Recheck the draft asset IDs after any replacement and repeat signing if they changed.
5. Obtain publication approval. Set the release target to the reviewed public source checkpoint. After publication, verify signed-out download, an eligible production updater check and website links.

## Signing-key recovery

Keep the working key outside GitHub and CI. Keep an encrypted portable backup and its passphrase separately. Test restoration read-only and sign a disposable message with the recovered key. A same-Mac backup does not cover loss of the Mac. Move a verified encrypted copy to owner-approved off-device storage when available.

During planned rotation, ship a reviewed update signed by the existing trusted key that embeds the new public key, or distribute the new trust root through the official manual channel. For loss, restore the backup or recover trust by manual reinstall. For suspected compromise, stop signed publication, remove affected updater assets, issue a public notice after approval and distribute a clean trust root through the official manual channel. Never accept a key from unsigned release metadata.

## Download links

Authorized GitHub release events trigger **Prepare download links**. It checks the official prerelease, asset IDs, signed metadata and checksums, then generates README and Pages patches. It has read-only permissions. Apply the patches through normal review so required checks remain in place. On withdrawal remove the affected asset immediately, run the generated patch through review, and verify the live links. It never promotes an older historical release. Installer and MIT source ZIP links stay separate. If the signing key rotates or the compatibility floor changes, review the link-preparation tool before the next release.

The repository social card is `docs/website/social-preview.png`. Use it in GitHub's social preview settings. The download guide shows an actual installer screenshot from an empty isolated store.
