#import <IOUSBHost/IOUSBHost.h>

BOOL Dtu245PlayAsi(IOUSBHostDevice *device, IOUSBHostPipe *pipe, uint16_t revision,
                   const char *path, uint32_t bitrate, BOOL (^shouldStop)(void), NSError **error);

// Source callback: fills buffer with up to `length` transport stream bytes.
// Returns the byte count (>0), 0 for end of stream (the remainder of the
// block and the tail are padded with null packets), or <0 on error. It runs
// on the calling thread and must not block indefinitely.
typedef int (*Dtu245AsiPacketSource)(uint8_t *buffer, size_t length, void *user);

BOOL Dtu245PlayAsiStream(IOUSBHostDevice *device, IOUSBHostPipe *pipe, uint16_t revision,
                         Dtu245AsiPacketSource source, void *user, uint32_t bitrate,
                         BOOL (^shouldStop)(void), NSError **error);
