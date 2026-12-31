#!/bin/sh
# Run explicitly from the verified Mountora app. Requires one authorized USB phone.
set -eu

fail() {
    printf '%s\n' "$*" >&2
    exit 1
}

[ "$#" = 1 ] || fail 'Usage: /bin/sh install-android-upload-helper.sh /absolute/path/to/platform-tools/adb'
adb=$1
case "$adb" in
    /*/adb) ;;
    *) fail 'Choose the absolute path to Google Platform-Tools adb.' ;;
esac
[ -f "$adb" ] && [ -x "$adb" ] || fail 'The selected adb is unavailable.'
/usr/bin/codesign --verify --strict -R='anchor apple generic and certificate leaf[subject.OU] = "EQHXZ8M8AV" and identifier "adb"' "$adb" ||
    fail 'The selected adb does not match the Google signing requirement.'

resources=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
app=$(CDPATH='' cd -- "$resources/../.." && pwd)
/usr/bin/codesign --verify --strict --deep "$app" || fail 'App bundle verification failed.'
asset="$resources/mountora-exclusive-upload-probe"
digest=$(/usr/bin/plutil -extract MountoraADBUploadAgentSHA256 raw "$app/Contents/Info.plist")
case "$digest" in ''|*[!0-9a-f]*) fail 'The app has no valid Android helper pin.' ;; esac
[ "${#digest}" = 64 ] || fail 'The app has no valid Android helper pin.'
[ -f "$asset" ] && [ ! -L "$asset" ] || fail 'Bundled helper is unavailable.'
actual=$(/usr/bin/shasum -a 256 < "$asset")
[ "${actual%% *}" = "$digest" ] || fail 'Bundled helper checksum mismatch.'

exec /usr/bin/env -i HOME="$HOME" PATH=/usr/bin:/bin "$adb" -d shell -T "
set -eu
PATH=/system/bin
[ \"\$(id -u)\" = 2000 ] || { echo 'Expected the ordinary Android shell user.' >&2; exit 1; }
case ,\$(getprop ro.product.cpu.abilist), in
    *,arm64-v8a,*) ;;
    *) echo 'The Android upload helper requires arm64-v8a.' >&2; exit 1 ;;
esac
directory=/data/local/tmp/mountora-exclusive-upload-probe.$digest
destination=\"\$directory/helper\"
private_directory() {
    [ ! -L \"\$directory\" ] && [ -d \"\$directory\" ] &&
        [ \"\$(stat -c '%u:%a' \"\$directory\")\" = '2000:700' ]
}
matches() {
    private_directory && [ ! -L \"\$destination\" ] && [ -f \"\$destination\" ] &&
        [ -x \"\$destination\" ] &&
        [ \"\$(stat -c '%u:%a:%h' \"\$destination\")\" = '2000:500:1' ] &&
        sum=\$(sha256sum < \"\$destination\") && [ \"\${sum%% *}\" = '$digest' ]
}
executable() {
    result=0
    \"\$destination\" </dev/null >/dev/null 2>&1 || result=\$?
    [ \"\$result\" = 2 ] # The pinned helper reports usage without arguments.
}
umask 077
if ! mkdir \"\$directory\"; then
    matches && executable || {
        echo 'Existing version directory is incomplete or unexpected. It was preserved.' >&2
        exit 1
    }
    echo 'The pinned Android helper is already installed.'
    exit 0
fi
private_directory || { echo 'Version directory identity or permissions are invalid.' >&2; exit 1; }
# mkdir reserves the checksum-specific namespace. Noclobber adds a second
# refusal at the leaf. Until checksum verification, the leaf is nonexecutable.
set -C
cat > \"\$destination\"
sum=\$(sha256sum < \"\$destination\")
[ \"\${sum%% *}\" = '$digest' ] || {
    echo 'Android transfer checksum mismatch. Incomplete installation preserved.' >&2
    exit 1
}
chmod 500 \"\$destination\"
matches && executable || {
    echo 'Installed helper could not be verified. Version directory preserved.' >&2
    exit 1
}
echo 'Installed and verified the pinned Android upload helper.'
" < "$asset"
