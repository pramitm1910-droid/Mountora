# Export an interrupted upload trial

This applies to the Advanced and Hybrid disposable fixture trial (up to 8 MiB). It does not enable editor saves, general writes or Standard MTP publication.

After a lost reply or interrupted verification, stop the session. Keep the phone copy unchanged. From the repository root run the following on the same Mac account with a fresh destination on a local disk.

```sh
python3 -B macos/WebDAVPrototype/upload_journal.py "$HOME/Recovered-upload.bin"
```

The command checks the private receipt, size and SHA-256, publishes an independent copy using a hard link from a temporary file and prints the digest. It refuses existing destinations. It never contacts Android, changes the outcome or permits a retry. A missing, older or damaged stage requires manual investigation.

The private directory `~/.mountora-exclusive-upload` contains **plaintext** payloads and device metadata. The receipt tracks only the latest request. An unresolved upload blocks subsequent uploads. Export before reconciliation to keep an independently verified copy.

Mountora leaves `upload-<id>.bin` files in place, including after verification, refusal, or an aborted stage. An open writer can change a file between a hash check and deletion. Mountora checks the stage before and after writing a terminal receipt and reports observed changes for inspection. It cannot exclude later writes or observe every change during a crash. It never automatically deletes a payload.

At 32 stages (up to 8 MiB each), a new trial stops before dispatch. To free space, quit the trial, preserve any pending or uncertain payload, and review older files in that private directory. Only remove a copy manually after confirming you no longer need it and there are no active writers. Leave the receipt and lock in place.
