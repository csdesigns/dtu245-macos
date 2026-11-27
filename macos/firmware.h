#ifndef DTU245_FIRMWARE_H
#define DTU245_FIRMWARE_H

#include <stddef.h>
#include <stdint.h>

typedef struct {
    uint8_t length;
    uint16_t address;
    uint8_t type;
    uint8_t data[16];
} Dtu245Fx2Record;

extern const Dtu245Fx2Record Dtu245Fx2Legacy[];
extern const Dtu245Fx2Record Dtu245Fx2Rev6[];
extern const size_t Dtu245Fx2LegacyCount;
extern const size_t Dtu245Fx2Rev6Count;

extern const uint8_t Dtu245PldLegacy[];
extern const uint8_t Dtu245PldRev5[];
extern const uint8_t Dtu245PldRev6[];
extern const size_t Dtu245PldLegacySize;
extern const size_t Dtu245PldRev5Size;
extern const size_t Dtu245PldRev6Size;

#endif
