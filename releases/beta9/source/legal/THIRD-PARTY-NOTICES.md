# Third-party Notices


## CPython

When PythonRuntime is bundled, this beta uses Python 3.14.11 from a Python Software Foundation-signed macOS framework. The package includes the release license and the upstream release's incorporated-software notices. See PythonRuntime/LICENSE.txt, PythonRuntime/INCORPORATED-SOFTWARE.rst and PythonRuntime/HACL-LICENSE.txt inside the app.

This distribution is modified. The runtime is thinned to arm64, its library install name is changed, and a small launcher invokes Py_BytesMain directly. Selected standard library modules are archived, build-host debug symbols and Python build configuration are omitted, selected native extensions are copied, and the packaged executable and libraries are ad hoc signed. The package omits site-packages, pip, Tk, SSL and the native Expat extensions. SQLite is included for private directory indexes and retains its upstream public-domain status. The DAV parser uses the Foundation framework supplied by macOS. [SQLite public-domain notice](https://www.sqlite.org/copyright.html). Python and other included material retain their upstream terms. [CPython 3.14.11 source and license information](https://github.com/python/cpython/tree/v3.14.11).

## Android tools

Advanced ADB operations use separately installed Google Android SDK Platform-Tools. Mountora does not redistribute ADB. For packages that include native Android helpers, the musl copyright and Zig license are included under Contents/Resources/AndroidHelperNotices. The release inventory lists the SHA-256 of each bundled helper.

## macOS and website

The Swift binaries use macOS frameworks and system libraries supplied by Apple, including AppKit, Foundation, NetFS, OSLog and IOUSBHost. Those frameworks are provided by macOS. GitHub hosts the website and the project's repository. The site uses local artwork and system fonts. Original Mountora logos and brand icons are reserved.

The candidate includes project Swift and Python source-derived binaries and scripts. Rights-confirmed first-party source is covered by the accompanying MIT license. See [Copyright, trademarks and non-affiliation](IP-NOTICES.md).
