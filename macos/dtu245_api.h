#ifndef DTU245_API_H
#define DTU245_API_H

/*
 * dtu245_api.h — C API for the DTU-245 FantASI user-space driver.
 *
 * Link against libdtu245.a (see the C API section of the README). The
 * library requires the IOUSBHost, IOKit and Foundation frameworks at
 * link time (macOS only).
 *
 * Model:
 *   dtu245_probe()   enumerate attached units
 *   dtu245_open()    open one unit; loads cold-boot firmware automatically
 *   dtu245_status()  ASI input state, FPGA firmware, factory serial
 *   dtu245_capture_start() / dtu245_capture_stop()
 *                    live ingest: 188-byte TS packets are delivered to a
 *                    callback on a library worker thread
 *   dtu245_transmit()
 *                    egress: 188-byte TS packets are pulled from a callback
 *                    on the calling thread, played at a fixed ASI clock rate
 *   dtu245_close()
 *
 * One session (capture or transmit) may be active per device at a time.
 * All callbacks are synchronous; keep them fast. The capture worker
 * checks the stop flag between packets, so dtu245_capture_stop() may take
 * up to one USB transfer (<= 63 KB) plus register polling to complete.
 */

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

#define DTU245_API_VERSION 1

struct dtu245_device;

int dtu245_version(void);

typedef struct {
    uint32_t location;   /* USB locationID (hex, as printed by `dtu245 probe`) */
    uint32_t link_speed; /* bps (e.g. 480000000 for USB 2.0) */
    uint16_t product;
    uint16_t revision;   /* bcdDevice */
    int cold_boot;       /* 1 = FX2 firmware not loaded yet */
} dtu245_device_info;

typedef struct {
    uint32_t firmware;      /* FPGA firmware version (0 = unknown) */
    int32_t  fifo_bytes;    /* ASI input FIFO load, -1 = unknown */
    int input_mode_sdi;     /* 1 = SDI, 0 = ASI, -1 = unknown */
    int receiver_active;    /* 0/1/-1 */
    int clock_detected;     /* 0/1/-1 */
    int asi_locked;         /* 0/1/-1 */
    int packet_size;        /* 188, 204, or 0 = undetected */
} dtu245_asi_status;

/* Capture sink: receives complete 188-byte-aligned TS packet chunks.
 * Called on the library worker thread. Return 0 to continue, or a
 * negative value to stop the capture (reported as a clean stop). */
typedef int (*dtu245_write_cb)(const uint8_t *data, size_t length, void *user);

/* Transmit source: fills buffer with up to `length` TS bytes. Called on
 * the calling thread. Return the byte count, 0 for end of stream (the
 * rest is padded with null packets and the output stops cleanly), or a
 * negative value to abort. Must not block indefinitely. */
typedef int (*dtu245_read_cb)(uint8_t *buffer, size_t length, void *user);

/* Enumerate attached DTU-245 units via cb (which may be NULL).
 * Returns the number of units found, or negative on error. */
int dtu245_probe(void (*cb)(const dtu245_device_info *info, void *user), void *user);

/* Open a unit. location = 0 selects the only attached unit (an error if
 * several are present); otherwise a USB locationID. Cold units are
 * initialized automatically (FX2 + FPGA firmware load, re-enumeration
 * wait). Progress is printed to stdout, like the CLI. Returns NULL on
 * failure; see dtu245_open_error(). */
struct dtu245_device *dtu245_open(uint32_t location);

/* Global error string for the most recent failed dtu245_open() call. */
const char *dtu245_open_error(void);

/* Release a device. Refused (returns 0) while a session is active.
 * Returns 1 on success. */
int dtu245_close(struct dtu245_device *dev);

/* Fill `status`; copy the factory serial into `serial` when non-NULL
 * (NUL-terminated; may stay empty if unreadable). Returns 0 on success. */
int dtu245_status(struct dtu245_device *dev, dtu245_asi_status *status,
                  char *serial, size_t serial_len);

/* Start live ingest..seconds = 0: capture until dtu245_capture_stop();
 * seconds > 0: stop after that many seconds. Returns 0 when the worker
 * started (the ASI input clock wait, up to 5 s, happens on the worker);
 * negative on error (session already active, no device, ...). */
int dtu245_capture_start(struct dtu245_device *dev, dtu245_write_cb write, void *user,
                         uint32_t seconds);

/* Stop an active capture and wait for the worker to finish. Returns 0
 * for a clean stop/timeout, negative if the capture failed (see
 * dtu245_last_error(dev)), or -2 if no capture is active. */
int dtu245_capture_stop(struct dtu245_device *dev);

/* Transmit (egress). Blocks until the source is exhausted (clean output
 * stop with null padding) or aborted. bitrate is the ASI clock rate in
 * bits per second (1 .. 214000000). Returns 0 on a clean run, negative
 * on error. dtu245_transmit_stop() may be called from another thread to
 * request an early stop (honored between USB blocks). */
int dtu245_transmit(struct dtu245_device *dev, dtu245_read_cb read, void *user,
                    uint32_t bitrate);
int dtu245_transmit_stop(struct dtu245_device *dev);

/* Error text for the last failed/finished session on this device. */
const char *dtu245_last_error(const struct dtu245_device *dev);

#ifdef __cplusplus
}
#endif

#endif /* DTU245_API_H */
