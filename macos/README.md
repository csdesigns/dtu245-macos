# DekTec DTU-245 on macOS

`dtu245` is a native command-line tool for the FantASI USB 2.0 adapter. It uses Apple's IOUSBHost framework and extracts DekTec's original firmware from the included Linux SDK at build time.

## Build and run

`make -C macos package` builds `macos/build/DTU-245-macOS.pkg` for the build Mac's architecture. The package installs `dtu245` in `/usr/local/bin` and documentation and licenses in `/usr/local/share/doc/dtu245`. After installation, use `dtu245` in place of `./macos/build/dtu245` in the examples below. The package is unsigned and the executable contains the firmware images.

Run these commands from the project root with the Xcode Command Line Tools installed. Python 3 is required only when extracting firmware from the original SDK.

```sh
make -C macos
./macos/build/dtu245 probe
./macos/build/dtu245 init
./macos/build/dtu245 status
```

`probe` lists the matching USB devices. If more than one is attached, append the hex location printed by `probe` to the other commands. A cold device may appear as **Unnamed device**. `init` loads the USB-controller image into RAM, waits for the same unit to reappear, loads the FPGA if needed, and checks its model register. Firmware is volatile and a USB power cycle can return the unit to cold boot.

`status` reads the DekTec factory serial number and the ASI input clock, lock, and FIFO state after initialization. `serial` prints only the factory serial number for use in scripts. The tool reads it from DekTec's EEPROM data. macOS System Information gets its serial from the USB descriptor, whose serial index is zero on this unit. [Apple USB descriptor documentation](https://developer.apple.com/documentation/usbdriverkit/iousbdevicedescriptor/iserialnumber?language=objc)

`test-tx` checks the USB-to-FIFO transfer path using null packets in HOLD mode. It clears the test data before returning.

## ASI playback and loopback

To play a 188-byte MPEG transport stream muxed at 4 Mbps, pass its bitrate in bits per second.

```sh
./macos/build/dtu245 play source.ts 4000000
```

For loopback, connect **ASI OUT** to **ASI IN** with a 75 Ω BNC cable. Use one `loopback` command so playback and capture share the same USB device session. This example plays `source.ts` and captures three seconds after detecting input. Choose a source that runs longer than the capture window and an output path that does not exist. [DekTec DTU-245 specifications](https://www.dektec.com/Products/Usb/DTU-245/)

```sh
./macos/build/dtu245 loopback source.ts received.ts 4000000 3
ffprobe -hide_banner received.ts
```

If you need a source file for that example, generate five seconds of MPEG-TS at 4 Mbps with FFmpeg.

```sh
ffmpeg -f lavfi -i testsrc2=size=320x240:rate=25 -t 5 \
  -c:v mpeg2video -b:v 2M -muxrate 4000000 -f mpegts source.ts
```

Connect a DVB-ASI signal to the input and specify how many seconds of 188-byte MPEG transport stream to capture.

```sh
./macos/build/dtu245 capture sample.ts 10
```

`capture` waits for an ASI input clock before starting. Choose an output path that does not already exist.

Run the tool from Terminal if a restricted runner reports `IOServiceOpen failed` with `0xe00002e2`.

## C API (libdtu245)

`make` also builds `build/libdtu245.a` with a C API (`dtu245_api.h`) for
embedding the driver in other programs; the installer places it in
`/usr/local/lib/libdtu245.a` with the header in `/usr/local/include`.

```c
#include <dtu245_api.h>

struct dtu245_device *dev = dtu245_open(0);  /* 0 = only unit; auto cold-init */
if (dev == NULL) { fprintf(stderr, "%s\n", dtu245_open_error()); return 1; }

dtu245_asi_status st; char serial[64];
dtu245_status(dev, &st, serial, sizeof(serial));

/* Live ingest: packets arrive on a library worker thread. */
static int sink(const uint8_t *data, size_t len, void *user) {
    return fwrite(data, 1, len, (FILE *)user) == len ? 0 : -1;  /* <0 stops */
}
FILE *out = fopen("capture.ts", "wb");
dtu245_capture_start(dev, sink, out, 0);   /* seconds = 0: until stopped */
/* ... later, from any thread: */
dtu245_capture_stop(dev);                  /* joins the worker */

/* Egress: pulls TS bytes from a callback, played at a fixed ASI clock. */
dtu245_transmit(dev, file_read_cb, in, 27000000);  /* blocking; EOF = clean stop */

dtu245_close(dev);
```

Link with `-ldtu245` plus `-framework Foundation -framework IOKit
-framework IOUSBHost` (macOS). One session (capture or transmit) may be
active per device. Capture is asynchronous (worker thread) so it can run
indefinitely and be stopped; transmit is synchronous and ends when the
source reports EOF. Keep callbacks fast; the stop request is honored
between USB transfers. USB access fails with `IOServiceOpen 0xe00002e2`
when called from restricted runners (see above) — run from a signed
binary or a terminal context.

## Scope

The port covers initialization, serial lookup, input status, 188-byte ASI playback and capture, a USB transmit FIFO diagnostic, and a C API for live capture/transmit. SD-SDI and an API compatible with the Linux DTAPI applications remain future work.

Cold initialization, serial lookup, the HOLD-mode transmit FIFO test, and 4 Mbps playback passed on Apple silicon with a revision-5 DTU-245 running FPGA firmware 9. The loopback run found no ASI input clock. End-to-end capture still needs a signal through the BNC connection.

DekTec's SDK and its firmware are covered by the included [DekTec Linux SDK license](../LinuxSDK/License). The FPGA programming source also retains DekTec's notice.
