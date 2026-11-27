#!/usr/bin/env python3
"""Emit the DTU-245 firmware arrays from DekTec's Linux driver as C source."""

import argparse
from pathlib import Path
import re
import sys


ARRAYS = {
    "FX2_MICROCODE_DTU245": ("Dtu245Fx2Record", "Dtu245Fx2Legacy", "Count"),
    "FX2_MICROCODE_DTU245_6": ("Dtu245Fx2Record", "Dtu245Fx2Rev6", "Count"),
    "PLD_FIRMWARE_DTU245": ("uint8_t", "Dtu245PldLegacy", "Size"),
    "PLD_FIRMWARE_DTU2X5": ("uint8_t", "Dtu245PldRev5", "Size"),
    "PLD_FIRMWARE_DTU245_6": ("uint8_t", "Dtu245PldRev6", "Size"),
}

LICENSE_HEADER = """/* Generated from DtuFwStore.c. Firmware (C) 2026 DekTec.

License for DekTec's Linux SDK. Version 1, August 2012

Copyright (C) 2000-2025 DekTec Digital Video B.V.

Redistribution and use in source and binary forms, with or without modification, are
permitted provided that the following conditions are met:
  1. Redistributions of source code must retain the above copyright notice, this list
     of conditions and the following disclaimer.
  2. Redistributions in binary format must reproduce the above copyright notice, this
     list of conditions and the following disclaimer in the documentation.

THIS SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED,
INCLUDING BUT NOT LIMITED TO WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR
PURPOSE AND NONINFRINGEMENT.
IN NO EVENT SHALL DEKTEC DIGITAL VIDEO BV, ITS AGENTS OR ITS EMPLOYEES BE LIABLE FOR
ANY DIRECT, INDIRECT, CONSEQUENTIAL, INCIDENTAL, OR OTHER DAMAGES (INCLUDING DAMAGES
FOR THE LOSS OF USE, INFORMATION, GOODWILL, PROFIT, WORK STOPPAGE, DATA, BUSINESS OR
REVENUE) UNDER ANY CIRCUMSTANCES, OR UNDER ANY LEGAL THEORY, WHETHER IN CONTRACT, IN
TORT, IN NEGLIGENCE, OR OTHERWISE, ARISING FROM THE USE OF, OR INABILITY TO USE THIS
SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGES.
*/
"""


def extract_arrays(path):
    declaration = re.compile(r"const (?:UInt8|DtuIntelHexRecord)\s+(\w+)\[\]\s*=\s*$")
    arrays = {}
    with path.open(encoding="utf-8") as source:
        for line in source:
            match = declaration.match(line)
            if match is None or match[1] not in ARRAYS:
                continue

            name = match[1]
            if next(source, "").strip() != "{":
                raise ValueError(f"Missing initializer for {name}")

            lines = []
            for line in source:
                if line.strip() == "};":
                    break
                lines.append(line)
            else:
                raise ValueError(f"Unterminated initializer for {name}")

            if not lines:
                raise ValueError(f"Empty initializer for {name}")
            if name in arrays:
                raise ValueError(f"Duplicate initializer for {name}")
            arrays[name] = "".join(lines)

    missing = ARRAYS.keys() - arrays.keys()
    if missing:
        raise ValueError(f"Firmware arrays not found: {', '.join(sorted(missing))}")
    return arrays


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="path to DtuFwStore.c")
    args = parser.parse_args()

    try:
        arrays = extract_arrays(args.source)
    except (OSError, ValueError) as error:
        parser.exit(1, f"{args.source}: {error}\n")

    print(LICENSE_HEADER)
    print('#include "firmware.h"')
    for name, (value_type, symbol, suffix) in ARRAYS.items():
        print(f"\nconst {value_type} {symbol}[] = {{")
        sys.stdout.write(arrays[name])
        print("};")
        size = f"sizeof({symbol})"
        if suffix == "Count":
            size += f" / sizeof({symbol}[0])"
        print(f"const size_t {symbol}{suffix} = {size};")


if __name__ == "__main__":
    main()
