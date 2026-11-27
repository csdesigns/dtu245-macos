# DTU-245 FantASI on macOS

An independent macOS user-space port for the DekTec DTU-245. It provides firmware initialization, factory serial lookup, and 188-byte DVB-ASI playback, capture, and loopback.

## Install

Build the installer from this checkout with the Xcode Command Line Tools, or use the Apple silicon installer from this repository's releases when available.

```sh
xcode-select --install  # If the Command Line Tools are missing
make -C macos package
sudo installer -pkg macos/build/DTU-245-macOS.pkg -target /
```

The installer is unsigned and installs the tool in `/usr/local/bin`. The local build targets the build Mac's architecture. The published firmware source is included in this checkout.

```sh
/usr/local/bin/dtu245 probe
/usr/local/bin/dtu245 init
/usr/local/bin/dtu245 status
```

See the [usage guide](macos/README.md) for ASI playback and a BNC loopback example. Tested on Apple silicon with revision-5 hardware and FPGA firmware 9. During testing, the input had no ASI clock, so end-to-end BNC capture remains unverified.

## DekTec notices

The DTU-245 firmware arrays retain DekTec's notices and are distributed under the [DekTec Linux SDK license](LinuxSDK/License). The adapted FPGA programming code retains its original notice in [pld.m](macos/pld.m). The installer includes both notices and the SDK license. Original SDK downloads are available from [DekTec](https://www.dektec.com/downloads/SDK/).
