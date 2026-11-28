#pragma once

#import <IOUSBHost/IOUSBHost.h>

// Interpreted view of the ASI input (non-printing; the CLI prints this).
typedef struct {
    int input_mode_sdi;  /* 1 = SDI, 0 = ASI, -1 = unknown */
    int receiver_active; /* 0/1/-1 */
    uint32_t fifo;       /* FIFO load in bytes */
    int clock_detected;  /* 0/1/-1 (ASI mode only) */
    int asi_locked;      /* 0/1/-1 (ASI mode only) */
    int packet_size;     /* 188, 204, or 0 = undetected (ASI mode only) */
} Dtu245AsiInputState;

BOOL Dtu245ReadAsiReceiveStatus(IOUSBHostDevice *device, uint16_t revision,
                                Dtu245AsiInputState *state, NSError **error);
BOOL Dtu245PrintAsiReceiveStatus(IOUSBHostDevice *device, uint16_t revision, NSError **error);

// Capture sink: receives complete 188-byte-aligned TS packet chunks.
// Return 0 to continue, or a negative value to stop the capture cleanly.
typedef int (*Dtu245AsiPacketSink)(const uint8_t *packets, size_t length, void *user);

BOOL Dtu245CaptureAsi(IOUSBHostDevice *device, IOUSBHostPipe *pipe, uint16_t revision,
                      const char *path, unsigned seconds, BOOL (^shouldStop)(void),
                      void (^startPlayback)(void), NSError **error);
BOOL Dtu245CaptureAsiStream(IOUSBHostDevice *device, IOUSBHostPipe *pipe, uint16_t revision,
                            Dtu245AsiPacketSink sink, void *user, unsigned seconds,
                            BOOL (^shouldStop)(void), void (^startPlayback)(void),
                            NSError **error);
// seconds == 0 means "until stopped" (no timeout).
