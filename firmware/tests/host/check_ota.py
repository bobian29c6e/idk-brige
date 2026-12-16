"""Compile the real IDF SRP implementation and OTA command loop against RAM flash."""
import os
from pathlib import Path
import tempfile
import subprocess

root = Path(__file__).resolve().parents[2]
sdk = Path(os.environ.get('IDF_PATH', Path.home() / 'esp/esp-idf'))/'components'
mbed = sdk/'mbedtls/mbedtls'
srp = sdk/'protocomm/src/crypto/srp6a'
ota = root/'components/otakulink_ota'
src = (ota/'ota.c').read_text()


def section(a,b):
    return src[src.index(a):src.index(b,src.index(a))]


with tempfile.TemporaryDirectory() as tmp:
    d = Path(tmp)
    lib = Path(os.environ.get('OTA_MBED_BUILD',d/'build'))
    if not (lib/'library/libmbedcrypto.a').exists():
        subprocess.run(['cmake','-S',mbed,'-B',lib,'-DENABLE_TESTING=OFF','-DENABLE_PROGRAMS=OFF',
                        '-DCMAKE_POLICY_VERSION_MINIMUM=3.5'],check=True,stdout=subprocess.DEVNULL)
        subprocess.run(['cmake','--build',lib,'-j6','--target','mbedcrypto'],check=True,stdout=subprocess.DEVNULL)
    (d/'esp_err.h').write_text('''#pragma once
typedef int esp_err_t;
#define ESP_OK 0
#define ESP_FAIL -1
#define ESP_ERR_INVALID_ARG 1
#define ESP_ERR_NO_MEM 2
''')
    (d/'esp_log.h').write_text('''#define ESP_LOGE(...)
#define ESP_LOGD(...)
#define ESP_LOGI(...)
#define ESP_LOG_BUFFER_HEX_LEVEL(...)
''')
    (d/'esp_http_server.h').write_text('typedef void *httpd_handle_t;')
    (d/'esp_random.h').write_text('''#include <stdlib.h>
#define esp_random arc4random
#define esp_fill_random arc4random_buf
''')
    (d/'logic.h').write_text(section('#define TAG','static void deadline')+
        section('static unsigned build','void ota_info')+section('typedef struct {','static esp_err_t status')+
        section('static void stop','static void request')+section('static void check_timeout','static void worker')+
        section('#include "esp_srp.h"','static void request(httpd_req_t *req)\n{'))
    subprocess.run(['cc','-std=gnu11','-Wno-pointer-sign','-Wno-format',f'-I{d}',f'-I{ota}',f'-I{mbed}/include',
        f'-I{sdk}/protocomm/include/crypto/srp6a',f'-I{sdk}/json/cJSON',srp/'esp_srp.c',srp/'esp_srp_mpi.c',
        sdk/'json/cJSON/cJSON.c',Path(__file__).with_name('ota_stub.c'),lib/'library/libmbedcrypto.a','-o',d/'esp'],check=True)
    subprocess.run(['node','tests/host/ota_test.cjs',d/'esp'],cwd=root,check=True)
