# Mountora Beta 7 source snapshot

This source snapshot records the build inputs for Mountora 0.2.9 build 33. The exact build source commit in the development repository is `4456b66a6db5054920d1ded3f8f32cc249dc1982`. The accepted archive SHA-256 is `a33e772989bb680e1288aaebf4fbc5bc269add1d8206a71741f9ebdc862b4c88`.

Build mode `downloads` used `MOUNTORA_BUILD_DELETE_TRIAL=1`, `MOUNTORA_BUILD_FILE_MANAGEMENT_PREVIEW=1` and the reviewed, bundled arm64 CPython 3.14.11 payload reused from Build 31. The Android helper is compiled from `validation/adb-atomic/staged-upload.c` with Zig 0.15.2 and `cc -target aarch64-linux-musl -static -D__ANDROID__=1 -std=c11 -O2 -fno-inline-functions -Wall -Wextra -Werror -s`. Its SHA-256 is `6402566fb14af6ef8d63bae8dc27322a8627a02e2e89e9c6ff53b11cd9659659`. The private rename candidate is excluded. Original branding asset digests are recorded under `branding`.

[Release and installation](https://github.com/pramitm1910-droid/Mountora/releases/tag/v0.1.0-beta.7)
