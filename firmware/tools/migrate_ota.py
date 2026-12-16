"""One-time USB migration. No serial access unless --port AND --mac are supplied."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import zlib
from littlefs import LittleFS, UserContext

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / 'build-ota'
FLASH = 0x400000
END = 0x3f0000
NEW_FS = 0x340000
PRODUCT = 'otakulink_JC4827W543_v1'


def require(condition, message):
    if not condition:
        raise ValueError(message)


def partitions(table):
    result = {}
    for i in range(0, len(table) - 31, 32):
        if table[i:i+2] == b'\xeb\xeb':
            require(hashlib.md5(table[:i]).digest() == table[i+16:i+32], 'partition checksum')
            return result
        magic, kind, sub, start, length, name, flags = struct.unpack_from('<HBBII16sI', table, i)
        require(magic == 0x50aa and flags == 0, 'unexpected partition flags or header')
        result[name.rstrip(b'\0').decode()] = (kind, sub, start, length)
    raise ValueError('partition MD5 missing')


def filesystem(data):
    # Never use the library's autoformat-on-mount-failure constructor.
    return LittleFS(context=UserContext(buffer=bytearray(data)), mount=False, block_size=4096,
                    block_count=len(data)//4096, read_size=128, prog_size=128, cache_size=512,
                    lookahead_size=128, block_cycles=512)


def extract(data):
    fs = filesystem(data)
    fs.mount()
    files = {}
    for name in fs.listdir('/'):
        require(name in ('codex.spr', 'codex.gif', 'codex.tmp', 'codex.spr.tmp'), 'unknown file: '+name)
        with fs.open('/'+name, 'rb') as f:
            files[name] = f.read()
    fs.unmount()
    return files


def pack(files, size):
    fs = filesystem(b'\xff'*size)
    fs.format()
    fs.mount()
    for name, data in files.items():
        with fs.open('/'+name, 'wb') as f:
            require(f.write(data) == len(data), 'short write')
    fs.unmount()
    image = bytes(fs.context.buffer)
    require(extract(image) == files, 'LittleFS verification failed')
    return image


def prepare(raw, directory):
    require(len(raw) == FLASH, 'expected a complete 4 MiB backup')
    old = partitions(raw[0x8000:0x9000])
    common = {'nvs': (1,2,0x9000,0x6000), 'phy_init': (1,1,0xf000,0x1000),
              'coredump': (1,3,END,0x10000)}
    require(old == dict(common, factory=(0,0,0x10000,0x280000),
                        littlefs=(1,0x83,0x290000,0x160000)), 'not the original de2d462 layout')
    require(raw[0x10050:0x10070].split(b'\0')[0] == b'otakulink_bridge', 'unknown original product')
    (directory/'nvs.bin').write_bytes(raw[0x9000:0xf000])
    files = extract(raw[0x290000:END])
    for name, data in files.items():
        (directory/name).write_bytes(data)
    pets = {k:v for k,v in files.items() if not k.endswith('.tmp')}
    # If a pet cannot fit, stop before writing ANY sector. Keep the verified exports.
    new = pack(pets, END-NEW_FS)
    table = (BUILD/'partition_table/partition-table.bin').read_bytes()
    require(partitions(table) == dict(common, otadata=(1,0,0x10000,8192),
        ota_0=(0,16,0x20000,0x190000), ota_1=(0,17,0x1b0000,0x190000),
        littlefs=(1,0x83,NEW_FS,END-NEW_FS)), 'OTA layout mismatch')
    app = BUILD/(PRODUCT+'.bin')
    subprocess.run([sys.executable, '-m', 'espsecure', 'verify_signature', '--version', '2',
                    '--keyfile', str(ROOT/'release.pub'), str(app)], check=True)
    data = app.read_bytes()
    require(data[80:112].split(b'\0')[0] == PRODUCT.encode() and data[12:14] == b'\x09\x00'
            and len(data) <= 0x180000, 'application or capacity mismatch')
    boot = (BUILD/'bootloader/bootloader.bin').read_bytes()
    require(len(boot) <= 0x8000 and boot[0] == 233 and boot[12:14] == b'\x09\x00'
            and len(table) <= 4096, 'bootloader or table invalid')
    # A confirmed slot A gives IDF a valid rollback candidate on the very first update.
    seq = struct.pack('<I',1)
    initial = (seq + b'\xff'*20 + struct.pack('<II',2,zlib.crc32(seq,0xffffffff))).ljust(8192,b'\xff')
    return {0x20000:data, NEW_FS:new, 0x10000:initial, 0x8000:table, 0:boot}


def write(esp, images):
    import esptool
    from io import BytesIO
    files = []
    for offset, data in images.items():
        obj = BytesIO(data)
        obj.name = hex(offset)
        files.append((offset, obj))
    esptool.write_flash(esp, argparse.Namespace(addr_filename=files, flash_size='keep',
        flash_freq='keep', flash_mode='keep', compress=True, no_compress=False, no_stub=False,
        force=False, encrypt=False, encrypt_files=None, erase_all=False))
    for offset, data in images.items():
        require(esp.read_flash(offset,len(data)) == data, 'read-back failed at '+hex(offset))


def main():
    import esptool
    parser = argparse.ArgumentParser()
    parser.add_argument('--port',required=True)
    parser.add_argument('--mac',required=True)
    parser.add_argument('--backup',type=Path,required=True)
    action = parser.add_mutually_exclusive_group()
    action.add_argument('--apply',action='store_true')
    action.add_argument('--restore',action='store_true')
    args = parser.parse_args()
    os.umask(0o077)
    directory = args.backup.resolve()
    require(ROOT.parent not in directory.parents, 'store backups outside the repository')
    backup = directory/'flash.bin'
    stamp = directory/'identity.json'
    require(args.restore or not directory.exists(), 'choose a new backup directory before connecting')
    if args.restore:
        require(backup.is_file() and stamp.is_file(), 'backup or identity file missing')
    rom = esptool.detect_chip(args.port)
    mac = bytes(rom.read_mac()).hex(':')
    print('Detected',rom.CHIP_NAME,mac)
    require(rom.CHIP_NAME == 'ESP32-S3' and mac == args.mac.lower(), 'wrong target')
    require(not rom.get_secure_boot_enabled() and not rom.get_flash_encryption_enabled(),
            'secure hardware requires a separate migration procedure')
    esp = rom.run_stub()
    esp.change_baud(460800)
    require(esptool.detect_flash_size(esp) == '4MB','wrong flash size')
    esp.flash_set_parameters(FLASH)
    if args.restore:
        original = backup.read_bytes()
        require(len(original)==FLASH and json.loads(stamp.read_text()) ==
                dict(mac=mac,sha256=hashlib.sha256(original).hexdigest()), 'wrong or damaged backup')
        write(esp,{0:original})
    else:
        directory.mkdir(parents=True,exist_ok=False,mode=0o700)
        original = esp.read_flash(0,FLASH)
        backup.write_bytes(original)
        require(original==backup.read_bytes()==esp.read_flash(0,FLASH), 'backup comparison failed')
        stamp.write_text(json.dumps(dict(mac=mac,sha256=hashlib.sha256(original).hexdigest())))
        for path in (backup, stamp, directory):
            fd = os.open(path, os.O_RDONLY)
            try:
                os.fsync(fd)
            finally:
                os.close(fd)
        try:
            images = prepare(original,directory)
        except Exception:
            esp.hard_reset()  # no writes yet, safely return to the original application
            raise
        if args.apply:
            write(esp,images)
            for start,end in [(0x9000,0x10000),(END,FLASH)]:
                require(esp.read_flash(start,end-start)==original[start:end], 'preserved sector mismatch')
        else:
            print('Backup and preflight complete. No flash writes.')
    esp.hard_reset()


if __name__ == '__main__':
    main()
