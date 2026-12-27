#!/usr/bin/env python3
import os
import struct
import sys


class Archive:
    def __init__(self, stream):
        self.stream = stream

    def exactly(self, size):
        data = self.stream.read(size)
        if len(data) != size:
            raise SystemExit("unpack-nar: the archive ends too early")
        return data

    def string(self):
        size = struct.unpack("<Q", self.exactly(8))[0]
        data = self.exactly(size)
        self.exactly(-size % 8)
        return data

    def expect(self, *words):
        for word in words:
            if self.string() != word:
                raise SystemExit("unpack-nar: not a Nix archive")

    def node(self, path, wanted):
        self.expect(b"(", b"type")
        kind = self.string()
        if kind == b"regular":
            word = self.string()
            if word == b"executable":
                self.expect(b"")
                word = self.string()
            if word == b"contents":
                data = self.string()
                if path in wanted:
                    wanted[path] = data
                word = self.string()
        elif kind == b"symlink":
            self.expect(b"target")
            self.string()
            word = self.string()
        else:
            word = self.string()
            while word == b"entry":
                self.expect(b"(", b"name")
                name = self.string().decode()
                self.expect(b"node")
                self.node(path + "/" + name if path else name, wanted)
                self.expect(b")")
                word = self.string()
        if word != b")":
            raise SystemExit("unpack-nar: not a Nix archive")


def main():
    if len(sys.argv) < 3:
        raise SystemExit("usage: unpack-nar.py DIRECTORY FILE... < archive.nar")
    wanted = {name: None for name in sys.argv[2:]}
    archive = Archive(sys.stdin.buffer)
    archive.expect(b"nix-archive-1")
    archive.node("", wanted)
    for name, data in wanted.items():
        if data is None:
            raise SystemExit("unpack-nar: no file " + name)
        path = os.path.join(sys.argv[1], os.path.basename(name))
        with open(path, "wb") as output:
            output.write(data)


main()
