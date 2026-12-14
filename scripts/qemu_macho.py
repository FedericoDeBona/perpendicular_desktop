"""Identify the code and data produced by a local QEMU relink."""

import hashlib
import struct


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def sections(path):
    data = path.read_bytes()
    if struct.unpack_from('<I', data)[0] != 0xfeedfacf:
        raise ValueError('Expected a thin ARM64 Mach-O')
    result = {}
    offset = 32
    for _ in range(struct.unpack_from('<I', data, 16)[0]):
        command, size = struct.unpack_from('<II', data, offset)
        if command == 0x19:
            for index in range(struct.unpack_from('<I', data, offset + 64)[0]):
                item = offset + 72 + 80 * index
                name = data[item:item + 16].split(b'\0')[0].decode()
                segment = data[item + 16:item + 32].split(b'\0')[0].decode()
                length, position = struct.unpack_from('<QI', data, item + 40)
                if position:
                    result[segment + ',' + name] = hashlib.sha256(data[position:position + length]).hexdigest()
        offset += size
    if '__TEXT,__text' not in result:
        raise ValueError('Missing executable code')
    return result
