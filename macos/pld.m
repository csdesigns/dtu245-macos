// DTU-245 programming sequence and waveform adapted from LinuxSDK/Drivers/Dtu/Source/Pld.c.
// Copyright (C) 2011-2016 DekTec Digital Video B.V.
// Redistribution and use in source and binary forms, with or without modification, are
// permitted provided that the following conditions are met:
//  1. Redistributions of source code must retain the above copyright notice, this list
//     of conditions and the following disclaimer.
//  2. Redistributions in binary format must reproduce the above copyright notice, this
//     list of conditions and the following disclaimer in the documentation.
//
// THIS SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED,
// INCLUDING BUT NOT LIMITED TO WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR
// PURPOSE AND NONINFRINGEMENT.
// IN NO EVENT SHALL DEKTEC DIGITAL VIDEO BV, ITS AGENTS OR ITS EMPLOYEES BE LIABLE FOR
// ANY DIRECT, INDIRECT, CONSEQUENTIAL, INCIDENTAL, OR OTHER DAMAGES (INCLUDING DAMAGES
// FOR THE LOSS OF USE, INFORMATION, GOODWILL, PROFIT, WORK STOPPAGE, DATA, BUSINESS OR
// REVENUE) UNDER ANY CIRCUMSTANCES, OR UNDER ANY THEORY OF LIABILITY, WHETHER IN CONTRACT,
// STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT
// OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGES.

#import "pld.h"

#import "firmware.h"
#import "usb.h"

#include <libkern/OSByteOrder.h>

enum {
    VendorOut = 0x40,
    ResetDevice = 0x80,
    SetProgrammingMode = 0x81,
    ProgrammingDone = 0x82,
    GeneralControlRegister = 0x0000,
    ProgrammingWordsPerTransfer = 1024,
    InitializationBytes = 10,
};

static BOOL PldError(NSError **error, NSString *stage, NSError *cause)
{
    if (error != NULL) {
        NSDictionary *info = @{NSLocalizedDescriptionKey: stage};
        if (cause != nil) {
            NSString *message = [NSString stringWithFormat:@"%@ (%@)", stage,
                                                          cause.localizedDescription];
            info = @{NSLocalizedDescriptionKey: message, NSUnderlyingErrorKey: cause};
        }
        *error = [NSError errorWithDomain:@"DTU-245 FPGA" code:1 userInfo:info];
    }
    return NO;
}

BOOL Dtu245LoadPld(IOUSBHostDevice *device, IOUSBHostPipe *pipe, uint16_t revision,
                   NSError **error)
{
    const uint8_t *firmware = Dtu245PldLegacy;
    size_t firmwareSize = Dtu245PldLegacySize;
    if (revision >= 6) {
        firmware = Dtu245PldRev6;
        firmwareSize = Dtu245PldRev6Size;
    } else if (revision == 5) {
        firmware = Dtu245PldRev5;
        firmwareSize = Dtu245PldRev5Size;
    }

    BOOL fastPassiveProgramming = revision >= 6;
    size_t wordsPerByte = fastPassiveProgramming ? 4 : 16;
    size_t bytesPerTransfer = ProgrammingWordsPerTransfer / wordsPerByte;
    NSMutableData *transfer = [NSMutableData dataWithLength:ProgrammingWordsPerTransfer *
                                                            sizeof(uint16_t)];
    NSError *cause = nil;
    if (!Dtu245Control(device, VendorOut, SetProgrammingMode, 0, 0, NULL, 0, &cause) ||
        !Dtu245Control(device, VendorOut, SetProgrammingMode, 1, 0, NULL, 0, &cause)) {
        return PldError(error, @"Could not enter FPGA programming mode", cause);
    }
    if (fastPassiveProgramming) {
        [NSThread sleepForTimeInterval:0.010];
    }

    // Zero bytes after the bitstream supply the clocks needed to initialize the PLD.
    size_t totalBytes = firmwareSize + InitializationBytes;
    for (size_t offset = 0; offset < totalBytes; offset += bytesPerTransfer) {
        size_t byteCount = MIN(bytesPerTransfer, totalBytes - offset);
        transfer.length = byteCount * wordsPerByte * sizeof(uint16_t);
        uint16_t *waveform = transfer.mutableBytes;
        for (size_t index = offset; index < offset + byteCount; index++) {
            uint8_t byte = index < firmwareSize ? firmware[index] : 0;
            // Word bit 1 carries the clock. Parallel mode shifts data bits 1–7 above it.
            if (fastPassiveProgramming) {
                uint16_t data = (byte & 1) | ((byte & 0xFE) << 1);
                waveform[0] = OSSwapHostToLittleInt16(data);
                waveform[1] = OSSwapHostToLittleInt16(data | 2);
                waveform[2] = waveform[0];
                waveform[3] = waveform[1];
                waveform += 4;
            } else {
                for (int bit = 0; bit < 8; bit++) {
                    uint16_t data = (byte >> bit) & 1;
                    *waveform++ = OSSwapHostToLittleInt16(data);
                    *waveform++ = OSSwapHostToLittleInt16(data | 2);
                }
            }
        }

        NSUInteger transferred = 0;
        if (![pipe sendIORequestWithData:transfer
                        bytesTransferred:&transferred
                       completionTimeout:2.0
                                   error:&cause]) {
            NSString *message = [NSString stringWithFormat:
                @"Could not write FPGA firmware at bitstream offset %zu", offset];
            return PldError(error, message, cause);
        }
        if (transferred != transfer.length) {
            NSString *message = [NSString stringWithFormat:
                @"FPGA firmware transfer wrote %lu of %lu bytes at bitstream offset %zu",
                (unsigned long)transferred, (unsigned long)transfer.length, offset];
            return PldError(error, message, nil);
        }
    }

    if (!Dtu245Control(device, VendorOut, ProgrammingDone, 1, 0, NULL, 0, &cause) ||
        !Dtu245Control(device, VendorOut, ResetDevice, 0, 0, NULL, 0, &cause)) {
        return PldError(error, @"Could not finish FPGA programming", cause);
    }
    uint32_t control = 0;
    if (!Dtu245ReadRegister(device, GeneralControlRegister, &control, &cause)) {
        return PldError(error, @"Could not read the FPGA identity after programming", cause);
    }
    unsigned int model = (control >> 16) & 0xFF;
    if (model != 245) {
        NSString *message = [NSString stringWithFormat:
            @"FPGA reported model %u after programming (expected 245)", model];
        return PldError(error, message, nil);
    }
    return YES;
}
