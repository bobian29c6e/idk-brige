"""Check release identity and archive immutable, increasing versions on the signing host."""
import argparse
import base64
from pathlib import Path
import re
from struct import unpack_from

root = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser()
parser.add_argument("bin",type=Path)
parser.add_argument("version")
parser.add_argument("--release",action="store_true")
args = parser.parse_args()
image = args.bin.read_bytes()
def require(ok, msg):
    if not ok:
        raise SystemExit(msg)

require(image[0]==0xe9 and unpack_from('<H',image,12)[0]==9 and
        image[48:80].rstrip(b'\0') == args.version.encode() and
        image[80:112].rstrip(b'\0') == b'otakulink_JC4827W543_v1', 'wrong product/version')
page = (root.parent/'mac-app/Sources/AIClockBridge/Resources/OTA.html').read_text()
public = ''.join((root/'release.pub').read_text().splitlines()[1:-1])
require(len(base64.b64decode(public))>384 and f"const spki='{public}'" in page, 'Bridge public key mismatch')
cfg = (args.bin.parent/'sdkconfig').read_text().splitlines()
for symbol in ['BOOTLOADER_APP_ROLLBACK_ENABLE','SECURE_SIGNED_ON_UPDATE_NO_SECURE_BOOT',
               'SECURE_SIGNED_APPS_RSA_SCHEME','ESP_TASK_WDT_PANIC']:
    require(f'CONFIG_{symbol}=y' in cfg, symbol+' must be enabled')
for symbol in ['SECURE_BOOT','SECURE_FLASH_ENC_ENABLED','BOOTLOADER_APP_ANTI_ROLLBACK']:
    require(f'CONFIG_{symbol}=y' not in cfg, symbol+' must be disabled')
if args.release:
    directory = Path.home()/'.otakulink/releases'
    directory.mkdir(parents=True,exist_ok=True)
    def parts(v):
        return tuple(int(s) for s in re.split('[.+]',v))
    new = parts(args.version)
    for old in directory.glob('*.bin'):
        last = parts(old.stem)
        require(new[:3]>last[:3] and new[3]>last[3], f'version and build must exceed {old.stem}')
    artifact = directory/(args.version+'.bin')
    with artifact.open('xb') as out:
        out.write(image)
    print('Archived',artifact)
