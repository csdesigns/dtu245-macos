#import "dtu245_device.h"
#include "asi_receive.h"
#include "asi_session.h"
#include "asi_transmit.h"
#include "vpd.h"

#include <ctype.h>
#include <errno.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef enum { Probe, Init, Status, Serial, Capture, Play, Loopback, TestTx } Command;

static int PrintError(const char *stage, NSError *error)
{
    fprintf(stderr, "%s: %s", stage, error.localizedDescription.UTF8String ?: "unknown error");
    if (error.localizedFailureReason != nil) {
        fprintf(stderr, " %s", error.localizedFailureReason.UTF8String);
    }
    if (error != nil) {
        fprintf(stderr, " [%s 0x%08x]", error.domain.UTF8String, (unsigned)error.code);
    }
    fputc('\n', stderr);
    return EXIT_FAILURE;
}

static int RunCommand(io_service_t service, Command command, const char *input, const char *output,
                      uint32_t bitrate, unsigned seconds)
{
    NSError *error = nil;
    Dtu245DeviceInfo info = Dtu245ReadDeviceInfo(service);
    if (command != Serial) {
        Dtu245PrintDeviceInfo(info);
    }
    IOUSBHostDevice *device = Dtu245OpenDevice(service, &error);
    IOObjectRelease(service);
    if (device == nil) {
        return PrintError("Opening DTU-245", error);
    }

    uint16_t revision = info.revision;
    if (revision < 6 && info.product == Dtu245AlternateProductID) {
        revision = 6;
    }

    uint32_t control = 0;
    if (command == Status || command == Serial) {
        if (!info.hasStrings) {
            fprintf(stderr, "The device is in cold boot. Run dtu245 init first.\n");
            return EXIT_FAILURE;
        }
        if (command == Serial) {
            NSString *serial = Dtu245ReadSerial(device, revision, &error);
            if (serial == nil) {
                return PrintError("Reading the factory serial number", error);
            }
            puts(serial.UTF8String);
            [device destroy];
            return EXIT_SUCCESS;
        }
        if (!Dtu245ReadRegister(device, 0, &control, &error)) {
            return PrintError("Reading FPGA general control", error);
        }
        if (((control >> 16) & 0xff) != 245) {
            fprintf(stderr, "FPGA is offline. Run dtu245 init first.\n");
            return EXIT_FAILURE;
        }
        printf("FPGA firmware version %u (GENCTRL 0x%08x)\n", (control >> 8) & 0xff, control);
        NSError *serialError = nil;
        NSString *serial = Dtu245ReadSerial(device, revision, &serialError);
        if (serial != nil) {
            printf("DekTec factory serial number: %s\n", serial.UTF8String);
        } else {
            PrintError("Factory serial number unavailable", serialError);
        }
        if (!Dtu245PrintAsiReceiveStatus(device, revision, &error)) {
            return PrintError("Reading ASI input status", error);
        }
        return EXIT_SUCCESS;
    }

    IOUSBHostInterface *interface = nil;
    IOUSBHostPipe *firmwarePipe = nil, *receivePipe = nil;
    if (!Dtu245EnsureReady(service, &info, &device, &interface, &firmwarePipe, &receivePipe,
                           &error)) {
        return PrintError("Preparing the DTU-245", error);
    }
    int result = EXIT_SUCCESS;
    if (command == TestTx) {
        if (!Dtu245TestAsiTransmitFifo(device, firmwarePipe, revision, &error)) {
            result = PrintError("Testing the ASI transmit FIFO", error);
        } else {
            printf("USB transmit FIFO test passed in HOLD mode.\n");
        }
    } else if (command == Capture || command == Play || command == Loopback) {
        if (!Dtu245RunAsiSession(device, firmwarePipe, receivePipe, revision, input, output,
                                 bitrate, seconds, &error)) {
            const char *stage = command == Capture ? "Capturing ASI" : "Playing ASI";
            if (command == Loopback) {
                stage = "ASI loopback";
            }
            result = PrintError(stage, error);
        }
    }
    [interface destroy];
    [device destroy];
    return result;
}

static void Usage(FILE *stream)
{
    fprintf(stream, "Usage: dtu245 probe\n"
                    "       dtu245 init [USB-location-hex]\n"
                    "       dtu245 status [USB-location-hex]\n"
                    "       dtu245 serial [USB-location-hex]\n"
                    "       dtu245 capture OUTPUT.ts SECONDS [USB-location-hex]\n"
                    "       dtu245 play INPUT.ts BITRATE [USB-location-hex]\n"
                    "       dtu245 loopback INPUT.ts OUTPUT.ts BITRATE SECONDS [USB-location-hex]\n"
                    "       dtu245 test-tx [USB-location-hex]\n");
}

static unsigned long ParsePositive(const char *text, int base, unsigned long max)
{
    if (!isxdigit((unsigned char)*text)) {
        return 0;
    }
    char *end;
    errno = 0;
    unsigned long parsed = strtoul(text, &end, base);
    if (errno != 0 || end == text || *end != '\0' || parsed > max) {
        return 0;
    }
    return parsed;
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        setvbuf(stdout, NULL, _IOLBF, 0);
        if (argc == 2 && strcmp(argv[1], "--help") == 0) {
            Usage(stdout);
            return EXIT_SUCCESS;
        }
        Command command;
        const char *input = NULL;
        const char *output = NULL;
        uint32_t bitrate = 0;
        unsigned seconds = 0;
        unsigned locationIndex = 0;
        if (argc == 2 && strcmp(argv[1], "probe") == 0) {
            command = Probe;
        } else if ((argc == 4 || argc == 5) && strcmp(argv[1], "capture") == 0) {
            command = Capture;
            output = argv[2];
            seconds = (unsigned)ParsePositive(argv[3], 10, UINT_MAX);
            locationIndex = 4;
        } else if ((argc == 4 || argc == 5) && strcmp(argv[1], "play") == 0) {
            command = Play;
            input = argv[2];
            bitrate = (uint32_t)ParsePositive(argv[3], 10, UINT32_MAX);
            locationIndex = 4;
        } else if ((argc == 6 || argc == 7) && strcmp(argv[1], "loopback") == 0) {
            command = Loopback;
            input = argv[2];
            output = argv[3];
            bitrate = (uint32_t)ParsePositive(argv[4], 10, UINT32_MAX);
            seconds = (unsigned)ParsePositive(argv[5], 10, UINT_MAX);
            locationIndex = 6;
        } else if ((argc == 2 || argc == 3) && strcmp(argv[1], "init") == 0) {
            command = Init;
            locationIndex = 2;
        } else if ((argc == 2 || argc == 3) && strcmp(argv[1], "status") == 0) {
            command = Status;
            locationIndex = 2;
        } else if ((argc == 2 || argc == 3) && strcmp(argv[1], "serial") == 0) {
            command = Serial;
            locationIndex = 2;
        } else if ((argc == 2 || argc == 3) && strcmp(argv[1], "test-tx") == 0) {
            command = TestTx;
            locationIndex = 2;
        } else {
            Usage(stderr);
            return EXIT_FAILURE;
        }
        if (output != NULL && seconds == 0) {
            fprintf(stderr, "Capture duration must be a positive number of seconds.\n");
            return EXIT_FAILURE;
        }
        if (input != NULL && bitrate == 0) {
            fprintf(stderr, "Playback bitrate must be a positive number of bits per second.\n");
            return EXIT_FAILURE;
        }
        uint32_t location = 0;
        if (locationIndex != 0 && locationIndex < (unsigned)argc) {
            location = (uint32_t)ParsePositive(argv[locationIndex], 16, UINT32_MAX);
            if (location == 0) {
                fprintf(stderr, "Invalid USB location: %s\n", argv[locationIndex]);
                return EXIT_FAILURE;
            }
        }

        BOOL ambiguous;
        io_service_t service =
            Dtu245FindDevice(location,
                             (command == Probe) ? ^(Dtu245DeviceInfo info) {
                                 Dtu245PrintDeviceInfo(info);
                             }
                                               : NULL,
                             &ambiguous);
        if (service == IO_OBJECT_NULL) {
            fprintf(stderr, "No DekTec DTU-245 found.\n");
            return EXIT_FAILURE;
        }
        if (command == Probe) {
            IOObjectRelease(service);
            return EXIT_SUCCESS;
        }
        if (ambiguous) {
            IOObjectRelease(service);
            fprintf(stderr, "Several DTU-245 devices found. Run probe and pass a USB location.\n");
            return EXIT_FAILURE;
        }
        return RunCommand(service, command, input, output, bitrate, seconds);
    }
}
