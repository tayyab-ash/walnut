#!/usr/bin/env python3
"""Regenerates Packages/WalnutCore/Tests/WalnutCoreTests/Fixtures.

Uses only tools that ship with macOS. The RAR samples named la-* come from
libarchive's own test suite (see Vendor/licenses), because no free tool can
write RAR. Everything else, including the hostile archives, is made here.
The password for every encrypted ZIP is "walnut".

Encrypted 7z files (enc-*) need 7-Zip's own command-line tool. Set SEVENZZ to
its path to remake them; otherwise the existing ones are kept.
"""
import binascii, io, os, random, shutil, struct, subprocess, tarfile, tempfile, zipfile, zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "Packages/WalnutCore/Tests/WalnutCoreTests/Fixtures"
LA = ROOT / "Vendor/.build/arm64/libarchive/libarchive/test"
PASSWORD = "walnut"

random.seed(1)
DATA = bytes(random.randrange(256) for _ in range(20_000)) + b"walnut " * 8_000

def run(*args, cwd=None):
    subprocess.run([str(a) for a in args], cwd=cwd, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

def tree(base: Path):
    (base / "folder").mkdir(parents=True)
    (base / "Ünïcödé").mkdir()
    (base / "hello.txt").write_text("Hello, Walnut!\n")
    (base / "folder/data.bin").write_bytes(DATA)
    (base / "folder/empty.txt").write_bytes(b"")
    (base / "Ünïcödé/日本語 🌰.txt").write_text("unicode\n")
    (base / "run.sh").write_text("#!/bin/sh\necho hi\n")
    (base / "run.sh").chmod(0o755)
    os.utime(base / "hello.txt", (1_600_000_000, 1_600_000_000))

NAMES = ["hello.txt", "folder", "Ünïcödé", "run.sh"]

def damage(name, source, at=0.5, count=8):
    data = bytearray((OUT / source).read_bytes())
    start = int(len(data) * at)
    for i in range(start, start + count):
        data[i] ^= 0xFF
    (OUT / name).write_bytes(data)

def truncate(name, source, keep=0.6):
    data = (OUT / source).read_bytes()
    (OUT / name).write_bytes(data[: int(len(data) * keep)])

# --- hostile archives -------------------------------------------------------

def zip_with(name, entries):
    """entries: (path, data, unix mode). Mode 0o120777 makes a symlink."""
    with zipfile.ZipFile(OUT / name, "w", zipfile.ZIP_DEFLATED) as z:
        for path, data, mode in entries:
            info = zipfile.ZipInfo("x")
            info.filename = path  # bypasses Python's own clean-up
            info.create_system = 3
            info.external_attr = mode << 16
            info.compress_type = zipfile.ZIP_DEFLATED
            z.writestr(info, data)

def tar_with(name, entries, mode="w"):
    """entries: (path, type, data or link target)"""
    with tarfile.open(OUT / name, mode, format=tarfile.PAX_FORMAT) as t:
        for path, kind, value in entries:
            info = tarfile.TarInfo(path)
            info.type = kind
            info.mode = 0o644
            if kind == tarfile.REGTYPE:
                info.size = len(value)
                t.addfile(info, io.BytesIO(value))
            else:
                if kind in (tarfile.SYMTYPE, tarfile.LNKTYPE):
                    info.linkname = value
                if kind == tarfile.DIRTYPE:
                    info.mode = 0o755
                t.addfile(info)

def vint(n):
    out = bytearray()
    while True:
        out.append((n & 0x7F) | (0x80 if n > 0x7F else 0))
        n >>= 7
        if not n:
            return bytes(out)

def rar5_block(body):
    sized = vint(len(body)) + body
    return struct.pack("<I", zlib.crc32(sized)) + sized

def rar5_with(name, entries):
    """Stored RAR5. entries: (path, data, symlink target or None)"""
    out = b"Rar!\x1a\x07\x01\x00" + rar5_block(vint(1) + vint(0) + vint(0))
    for path, data, target in entries:
        raw = path.encode()
        extra = b""
        if target is not None:
            record = vint(5) + vint(1) + vint(0) + vint(len(target.encode())) + target.encode()
            extra = vint(len(record)) + record
        flags = 2 | (1 if extra else 0)
        body = vint(2) + vint(flags) + (vint(len(extra)) if extra else b"") + vint(len(data))
        body += vint(4) + vint(len(data)) + vint(0o120777 if target else 0o100644)
        body += struct.pack("<I", zlib.crc32(data)) + vint(0) + vint(1) + vint(len(raw)) + raw + extra
        out += rar5_block(body) + data
    out += rar5_block(vint(5) + vint(0) + vint(0))
    (OUT / name).write_bytes(out)

def uudecode(name, source):
    out = bytearray()
    lines = (LA / source).read_bytes().splitlines()
    start = next(i for i, line in enumerate(lines) if line.startswith(b"begin "))
    for line in lines[start + 1:]:
        if line == b"end":
            break
        if line:
            out += binascii.a2b_uu(line)
    (OUT / name).write_bytes(out)

def make_encrypted_7z(tool):
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp) / "tree"
        tree(base)
        def add(name, *options, files=NAMES, password=PASSWORD):
            run(tool, "a", "-snl", f"-p{password}", *options, OUT / name, *files, cwd=base)
        add("enc-basic.7z")
        add("enc-names.7z", "-mhe=on")
        add("enc-stored.7z", "-mx0")
        add("enc-unicode-password.7z", password="pässwörd 🌰")
        # Two passwords in one archive
        add("enc-two-passwords.7z", files=["hello.txt"], password="first")
        add("enc-two-passwords.7z", files=["run.sh"], password="second")
        os.symlink("hello.txt", base / "link")
        add("enc-symlink.7z", files=["hello.txt", "link"])
        os.remove(base / "link")
        os.symlink("../../outside", base / "link")
        add("enc-symlink-escape.7z", files=["hello.txt", "link"])
        add("enc-traversal.7z", files=["hello.txt"])
        run(tool, "rn", f"-p{PASSWORD}", OUT / "enc-traversal.7z", "hello.txt", "../evil.txt")
        (base / "zeros.bin").write_bytes(b"\0" * 20_000_000)
        add("enc-bomb.7z", files=["zeros.bin"])
    damage("enc-corrupt.7z", "enc-stored.7z", 0.3)

def main():
    OUT.mkdir(parents=True, exist_ok=True)
    tool = os.environ.get("SEVENZZ")
    for old in OUT.iterdir():
        if tool or not old.name.startswith("enc-"):
            old.unlink()
    if tool:
        make_encrypted_7z(tool)
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp) / "tree"
        tree(base)
        run("zip", "-rqX", OUT / "basic.zip", *NAMES, cwd=base)
        run("zip", "-rqX", "-P", PASSWORD, OUT / "zipcrypto.zip", *NAMES, cwd=base)
        run("bsdtar", "-cf", OUT / "aes256.zip", "--format", "zip", "--options", "zip:encryption=aes256",
            "--passphrase", PASSWORD, *NAMES, cwd=base)
        run("bsdtar", "-cf", ROOT / "AppTests/locked.zip", "--format", "zip", "--options", "zip:encryption=aes256",
            "--passphrase", PASSWORD, "hello.txt", cwd=base)
        run("bsdtar", "-cf", OUT / "basic.7z", "--format", "7zip", *NAMES, cwd=base)
        run("bsdtar", "-cf", OUT / "basic.tar", "--no-mac-metadata", *NAMES, cwd=base)
        run("bsdtar", "-czf", OUT / "basic.tar.gz", "--no-mac-metadata", *NAMES, cwd=base)
        run("hdiutil", "makehybrid", "-iso", "-joliet", "-o", OUT / "basic.iso", base)

    # Damaged
    damage("corrupt.zip", "basic.zip", 0.3)
    truncate("truncated.zip", "basic.zip")
    damage("corrupt-aes256.zip", "aes256.zip", 0.3)
    damage("corrupt.7z", "basic.7z", 0.3)
    truncate("truncated.7z", "basic.7z")
    truncate("truncated.tar", "basic.tar", 0.5)
    truncate("truncated.tar.gz", "basic.tar.gz")
    damage("corrupt.tar.gz", "basic.tar.gz", 0.4)
    gz = bytearray((OUT / "basic.tar.gz").read_bytes()); gz[-6] ^= 0xFF
    (OUT / "bad-checksum.tar.gz").write_bytes(gz)
    truncate("truncated.iso", "basic.iso", 0.1)  # the rest is mostly padding
    (OUT / "garbage.zip").write_bytes(DATA[:5000])
    (OUT / "plain.txt").write_text("not an archive\n" * 50)

    # Hostile
    F, L = 0o100644, 0o120777
    zip_with("traversal.zip", [("ok.txt", b"ok", F), ("../../evil.txt", b"evil", F)])
    zip_with("inner-traversal.zip", [("a/../../evil.txt", b"evil", F)])
    zip_with("absolute.zip", [("/tmp/walnut-evil.txt", b"evil", F)])
    zip_with("windows-absolute.zip", [("C:\\evil.txt", b"evil", F)])
    zip_with("symlink-escape.zip", [("link", b"../outside", L)])
    zip_with("symlink-absolute.zip", [("link", b"/etc", L)])
    zip_with("symlink-through.zip", [("link", b"../outside", L), ("link/evil.txt", b"evil", F)])
    zip_with("symlink-through-inside.zip", [("link", b"real", L), ("link/file.txt", b"x", F)])
    # Each link looks fine alone, but "d/e/up" is the root, so "sneaky" is two above it.
    zip_with("symlink-chain.zip", [("d/e/file.txt", b"x", F), ("d/e/up", b"../..", L), ("sneaky", b"d/e/up/../..", L)])
    zip_with("symlink-loop.zip", [("a", b"b", L), ("b", b"a", L)])
    zip_with("symlink-ok.zip", [("real/file.txt", b"linked", F), ("link", b"real/file.txt", L),
                                ("real/up", b"../real", L)])
    zip_with("same-names.zip", [("Read.txt", b"one", F), ("read.txt", b"two", F), ("Read.txt", b"three", F)])
    zip_with("setuid.zip", [("tool", b"x", 0o104777)])
    zip_with("bomb.zip", [("zeros.bin", b"\0" * 20_000_000, F)])
    zip_with("macosx.zip", [("a.txt", b"a", F), ("__MACOSX/._a.txt", b"fork", F)])
    zip_with("file-as-folder.zip", [("a", b"1", F), ("a/b", b"2", F)])
    zip_with("long-name.zip", [("n" * 300, b"1", F)])
    R, S, H, D = tarfile.REGTYPE, tarfile.SYMTYPE, tarfile.LNKTYPE, tarfile.DIRTYPE
    tar_with("traversal.tar", [("../evil.txt", R, b"evil")])
    tar_with("absolute.tar.gz", [("/tmp/walnut-evil.txt", R, b"evil")], "w:gz")
    tar_with("symlink-escape.tar", [("link", S, "../../outside")])
    tar_with("hardlink-escape.tar", [("link", H, "../../outside")])
    tar_with("hardlink-absolute.tar", [("link", H, "/etc/hosts")])
    tar_with("hardlink-via-symlink.tar", [("s", S, "/etc"), ("link", H, "s/hosts")])
    tar_with("hardlink-ok.tar", [("dir", D, None), ("dir/a.txt", R, b"shared"), ("b.txt", H, "dir/a.txt")])
    tar_with("special.tar", [("pipe", tarfile.FIFOTYPE, None), ("dev", tarfile.CHRTYPE, None), ("a.txt", R, b"a")])
    rar5_with("traversal.rar", [("../evil.txt", b"evil", None)])
    rar5_with("symlink-escape.rar", [("link", b"", "../../outside")])
    rar5_with("stored.rar", [("hello.txt", b"Hello, Walnut!\n", None), ("Ünïcödé/日本語 🌰.txt", b"unicode\n", None),
                             ("link", b"", "hello.txt")])
    damage("corrupt.rar", "stored.rar", 0.3, 1)

    # A name in CP437, without the UTF-8 flag, as old DOS tools wrote it.
    zip_with("cp437.zip", [("caf#.txt", b"old", F)])
    data = (OUT / "cp437.zip").read_bytes().replace(b"caf#", b"caf\x82")
    (OUT / "cp437.zip").write_bytes(data)

    # RAR from libarchive's tests
    for name, source in {
        "la-rar4.rar": "test_read_format_rar.rar.uu",
        "la-rar4-compressed.rar": "test_read_format_rar_compress_normal.rar.uu",
        "la-rar4-unicode.rar": "test_read_format_rar_unicode.rar.uu",
        "la-rar4-encrypted.rar": "test_read_format_rar4_encrypted.rar.uu",
        "la-rar4-encrypted-names.rar": "test_read_format_rar4_encrypted_filenames.rar.uu",
        "la-rar5-compressed.rar": "test_read_format_rar5_compressed.rar.uu",
        "la-rar5-solid.rar": "test_read_format_rar5_solid.rar.uu",
        "la-rar5-unicode.rar": "test_read_format_rar5_unicode.rar.uu",
        "la-rar5-symlink.rar": "test_read_format_rar5_symlink.rar.uu",
        "la-rar5-hardlink.rar": "test_read_format_rar5_hardlink.rar.uu",
        "la-rar5-encrypted.rar": "test_read_format_rar5_encrypted.rar.uu",
        "la-rar5-encrypted-names.rar": "test_read_format_rar5_encrypted_filenames.rar.uu",
        "la-rar4-solid-encrypted.rar": "test_read_format_rar4_solid_encrypted.rar.uu",
        "la-rar4-solid-encrypted-names.rar": "test_read_format_rar4_solid_encrypted_filenames.rar.uu",
        "la-rar5-solid-encrypted.rar": "test_read_format_rar5_solid_encrypted.rar.uu",
        "la-rar5-solid-encrypted-names.rar": "test_read_format_rar5_solid_encrypted_filenames.rar.uu",
        "la-rar4-volume.rar": "test_rar_multivolume_single_file.part1.rar.uu",
        "la-rar5-volume.rar": "test_read_format_rar5_multiarchive.part01.rar.uu",
        "la-7z-encrypted.7z": "test_read_format_7zip_encryption.7z.uu",
        "la-7z-encrypted-names.7z": "test_read_format_7zip_encryption_header.7z.uu",
    }.items():
        uudecode(name, source)
    shutil.copy(OUT / "la-rar5-solid-encrypted-names.rar", ROOT / "AppTests/locked.rar")
    truncate("truncated.rar", "la-rar4-compressed.rar")
    damage("corrupt-rar4.rar", "la-rar4-compressed.rar", 0.3, 2)
    damage("corrupt-rar5-compressed.rar", "la-rar5-compressed.rar", 0.5, 2)

    # Mark a RAR4 file as solid and repair its header checksum.
    data = bytearray((OUT / "la-rar4.rar").read_bytes())
    pos = 7
    while data[pos + 2] != 0x74:
        pos += struct.unpack_from("<H", data, pos + 5)[0]
    size = struct.unpack_from("<H", data, pos + 5)[0]
    data[pos + 3] |= 0x10
    struct.pack_into("<H", data, pos, zlib.crc32(bytes(data[pos + 2:pos + size])) & 0xFFFF)
    (OUT / "solid-rar4.rar").write_bytes(data)

if __name__ == "__main__":
    main()
