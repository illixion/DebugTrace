"""Mach-O entry manifests. Only thin arm64 images with explicit exported boundaries."""
import os
import mmap
import struct
import uuid


def image_entries(path):
    try:
        with open(path, 'rb') as handle:
            if os.fstat(handle.fileno()).st_size < 32:
                return {}
            with mmap.mmap(handle.fileno(), 0, access=mmap.ACCESS_READ) as data:
                return _image_entries(data)
    except (struct.error, UnicodeDecodeError, IndexError) as error:
        raise ValueError(f'invalid Mach-O image: {path}') from error


def _image_entries(data):
    magic, cpu, subtype, _, count, _, _, _ = struct.unpack_from('<8I', data)
    if magic != 0xfeedfacf or cpu != 0x100000c or subtype & 0xffffff == 2:
        return {}  # fat and arm64e require their own verified backend
    cursor, sections, symbols, image_uuid = 32, [], None, None
    for _ in range(count):
        command, size = struct.unpack_from('<II', data, cursor)
        if size < 8 or cursor + size > len(data):
            raise ValueError('invalid Mach-O load command')
        if command == 0x1b:
            image_uuid = str(uuid.UUID(bytes=data[cursor+8:cursor+24])).upper()
        elif command == 2:
            symbols = struct.unpack_from('<4I', data, cursor+8)
        elif command == 0x19:
            section_count = struct.unpack_from('<I', data, cursor+64)[0]
            for i in range(section_count):
                off = cursor + 72 + i * 80
                name, segment, address, length, offset = struct.unpack_from('<16s16sQQI', data, off)
                sections.append((name.rstrip(b'\0'), segment.rstrip(b'\0'), address, length, offset))
        cursor += size
    if not symbols or not image_uuid:
        return {}
    symoff, nsyms, stroff, strsize = symbols
    names = []
    for i in range(nsyms):
        string, kind, section, _, address = struct.unpack_from('<IBBHQ', data, symoff + i * 16)
        if kind & 0xe0 or kind & 0xe != 0xe or section == 0 or section > len(sections):
            continue
        if string >= strsize:
            raise ValueError('invalid Mach-O symbol')
        end = data.find(b'\0', stroff + string, stroff + strsize)
        if end < 0:
            raise ValueError('unterminated Mach-O symbol')
        name = data[stroff + string:end].decode('utf-8')
        names.append((address, section, name, kind & 1))
    result = {}
    for address, section, name, exported in names:
        if not exported or not name.startswith('_debugtrace_entry_'):
            continue
        secname, segment, start, length, offset = sections[section-1]
        if (secname, segment) != (b'__text', b'__TEXT'):
            continue
        following = min([a for a, s, _, _ in names if s == section and a > address] + [start + length])
        if following - address < 16:
            raise ValueError(f'{name[1:]} has fewer than 16 bytes; use a larger explicit boundary')
        fileoff = offset + address - start
        if address < start or fileoff + 16 > len(data):
            raise ValueError('invalid entry section offset')
        for word in struct.unpack_from('<4I', data, fileoff):
            if word & 0xfc000000 == 0x94000000 or word & 0xfffffc1f == 0xd63f0000:
                raise ValueError(f'{name[1:]} calls from its first 16 bytes; an active return address could enter overwritten code')
        result[name[1:]] = {'uuid': image_uuid, 'bytes': list(data[fileoff:fileoff+16])}
    return result


def product_entries(products):
    result = {}
    for root, dirs, files in os.walk(products):
        dirs[:] = [d for d in dirs if not d.endswith(('.dSYM', '.swiftmodule'))]
        for name in files:
            path = os.path.join(root, name)
            if os.path.islink(path) or not (os.access(path, os.X_OK) or name.endswith('.dylib')):
                continue
            for symbol, entry in image_entries(path).items():
                if symbol in result and result[symbol] != entry:
                    raise ValueError(f'ambiguous entry symbol {symbol}; select one product directory')
                result[symbol] = entry
    return result
