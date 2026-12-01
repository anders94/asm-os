#!/usr/bin/env python3
"""Build a FAT16 filesystem image containing a few files (for the EFI System
Partition). Usage:

    mkfat.py OUT.img SIZE_MIB DEST=SRC [DEST=SRC ...]

DEST is an absolute path with 8.3 components, e.g. /EFI/BOOT/BOOTX64.EFI.
"""
import struct
import sys

SECTOR = 512
SPC = 4                 # sectors per cluster (2 KiB clusters)
RESERVED = 4
NFATS = 2
ROOT_ENTRIES = 512


def name83(name):
    name = name.upper()
    if "." in name:
        base, ext = name.rsplit(".", 1)
    else:
        base, ext = name, ""
    if len(base) > 8 or len(ext) > 3 or not base:
        raise SystemExit(f"mkfat: '{name}' is not a valid 8.3 name")
    return base.ljust(8).encode() + ext.ljust(3).encode()


def dirent(name11, attr, cluster, size):
    # time/date: 2026-01-01 00:00
    date = ((2026 - 1980) << 9) | (1 << 5) | 1
    return struct.pack("<11sBBBHHHHHHHI", name11, attr, 0, 0, 0, date, date,
                       0, 0, date, cluster, size)


class Fat16:
    def __init__(self, size_mib):
        self.total = size_mib * 1024 * 1024 // SECTOR
        clusters = self.total // SPC
        self.fat_sectors = ((clusters + 2) * 2 + SECTOR - 1) // SECTOR
        self.root_sectors = ROOT_ENTRIES * 32 // SECTOR
        self.data_start = RESERVED + NFATS * self.fat_sectors + self.root_sectors
        self.nclusters = (self.total - self.data_start) // SPC
        if not 4085 <= self.nclusters < 65525:
            raise SystemExit("mkfat: size gives a non-FAT16 cluster count")
        self.fat = [0xFFF8, 0xFFFF] + [0] * self.nclusters
        self.next_free = 2
        self.data = {}            # cluster -> bytes
        self.root = []            # list of dirent bytes
        self.dirs = {"/": None}   # path -> list of entries (None = root)
        self.dir_cluster = {"/": 0}
        self.children = {"/": self.root}

    def alloc_chain(self, nbytes):
        csize = SPC * SECTOR
        n = max(1, (nbytes + csize - 1) // csize)
        first = self.next_free
        for i in range(n):
            c = self.next_free + i
            self.fat[c] = c + 1 if i < n - 1 else 0xFFFF
        self.next_free += n
        if self.next_free > self.nclusters + 2:
            raise SystemExit("mkfat: image full")
        return first, n

    def mkdir(self, path):
        if path in self.children:
            return
        parent, name = path.rsplit("/", 1)
        parent = parent or "/"
        self.mkdir(parent)
        cl, _ = self.alloc_chain(SPC * SECTOR)
        self.dir_cluster[path] = cl
        self.children[path] = [
            dirent(b".          ", 0x10, cl, 0),
            dirent(b"..         ", 0x10, self.dir_cluster[parent], 0),
        ]
        self.children[parent].append(dirent(name83(name), 0x10, cl, 0))

    def add_file(self, path, content):
        parent, name = path.rsplit("/", 1)
        parent = parent or "/"
        self.mkdir(parent)
        cl, n = self.alloc_chain(len(content))
        csize = SPC * SECTOR
        for i in range(n):
            self.data[cl + i] = content[i * csize:(i + 1) * csize]
        self.children[parent].append(dirent(name83(name), 0x20, cl, len(content)))

    def image(self):
        img = bytearray(self.total * SECTOR)
        bs = struct.pack("<3s8sHBHBHHBHHHII", b"\xEB\x3C\x90", b"ASMOS   ",
                         SECTOR, SPC, RESERVED, NFATS, ROOT_ENTRIES,
                         self.total if self.total < 65536 else 0, 0xF8,
                         self.fat_sectors, 32, 64, 0,
                         0 if self.total < 65536 else self.total)
        bs += struct.pack("<BBBI11s8s", 0x80, 0, 0x29, 0x41534D4F,
                          b"ASMOS-ESP  ", b"FAT16   ")
        img[0:len(bs)] = bs
        img[510:512] = b"\x55\xAA"
        fat = struct.pack(f"<{len(self.fat)}H", *self.fat)
        for i in range(NFATS):
            off = (RESERVED + i * self.fat_sectors) * SECTOR
            img[off:off + len(fat)] = fat
        root = b"".join(self.root)
        off = (RESERVED + NFATS * self.fat_sectors) * SECTOR
        img[off:off + len(root)] = root
        for path, ents in self.children.items():
            if path == "/":
                continue
            self.data[self.dir_cluster[path]] = b"".join(ents)
        for cl, chunk in self.data.items():
            off = (self.data_start + (cl - 2) * SPC) * SECTOR
            img[off:off + len(chunk)] = chunk
        return img


def main():
    if len(sys.argv) < 3:
        raise SystemExit(__doc__)
    out, size = sys.argv[1], int(sys.argv[2])
    fs = Fat16(size)
    for spec in sys.argv[3:]:
        dest, src = spec.split("=", 1)
        with open(src, "rb") as f:
            fs.add_file(dest.rstrip("/"), f.read())
    with open(out, "wb") as f:
        f.write(fs.image())


if __name__ == "__main__":
    main()
