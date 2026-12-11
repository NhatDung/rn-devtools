#!/usr/bin/env python3
"""Lower LC_BUILD_VERSION minos of thin arm64/x86_64 Mach-O object files in place.
Usage: lower-minos.py MAJOR.MINOR file.o ..."""
import struct, sys

LC_BUILD_VERSION = 0x32
major, minor = map(int, sys.argv[1].split("."))
want = (major << 16) | (minor << 8)

for path in sys.argv[2:]:
    with open(path, "r+b") as f:
        data = bytearray(f.read())
        magic, = struct.unpack_from("<I", data, 0)
        if magic != 0xFEEDFACF:
            continue
        ncmds, = struct.unpack_from("<I", data, 16)
        off = 32
        for _ in range(ncmds):
            cmd, size = struct.unpack_from("<II", data, off)
            if cmd == LC_BUILD_VERSION:
                minos, = struct.unpack_from("<I", data, off + 12)
                if minos > want:
                    struct.pack_into("<I", data, off + 12, want)
            off += size
        f.seek(0)
        f.write(data)
