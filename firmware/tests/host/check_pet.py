"""Exercise real pet transaction code on private directories with simulated capacity/NVS."""
from pathlib import Path
from tempfile import TemporaryDirectory
import subprocess
src = (Path(__file__).resolve().parents[2]/'components/otakulink_sprite/src/otakulink_sprite.c').read_text()
code = r'''
#include <stdio.h>
#include <stdbool.h>
#include <stdint.h>
#include <errno.h>
#include <assert.h>
#include <string.h>
#include <unistd.h>
#include <sys/stat.h>
typedef int nvs_handle_t, esp_err_t;
enum {ESP_OK, ESP_FAIL, ESP_ERR_NO_MEM, ESP_ERR_INVALID_STATE};
static size_t avail=900000;
static int fail;
#define nvs_set_u8(...) fail
#define nvs_commit(...) 0
#define monitor_if_needed()
#define otakulink_state_set_custom_sprite(...)
#define esp_littlefs_info(p,t,u) (*(t)=avail,*(u)=0,0)
#define esp_vfs_fat_info(p,t,u) (*(t)=1000000,*(u)=900000,0)
#undef strlcpy
#define strlcpy(a,b,n) snprintf(a,n,"%s",b)
'''
code += src[src.index('#define LITTLEFS_BASE'):src.index('// The animation')].replace('"/littlefs"', '"flash"').replace('"/sdcard/', '"card/')
code += src[src.index('// Only HTTP'):]
code += r'''
static int first(int k) {
    FILE *f=fopen(paths[k][slot[k]],"rb"); assert(f);int ch=fgetc(f); fclose(f); return ch;
}
#define send(k,v,t) otakulink_sprite_update(k,(const uint8_t*)v,1,t)
int main(void) {
    mkdir("flash",0700);
    assert(!send(0,"a","") && !send(1,"A",""));
    assert(!send(0,"b","one"));
    assert(send(1,"B","two")==ESP_ERR_INVALID_STATE);
    avail=0;
    assert(send(1,"B","one")==ESP_ERR_NO_MEM);
    assert(first(0)=='a' && first(1)=='A' && space_error);
    mkdir("card",0700);
    assert(!send(0,"c","two") && !send(1,"C","two"));
    assert(first(0)=='c' && first(1)=='C' && on_sd(slot[1]) && !space_error);
    fail=1;avail=900000;
    assert(!send(0,"d","three") && send(1,"D","three")==ESP_FAIL);
    assert(first(0)=='c' && first(1)=='C');
    fail=0;
    assert(!send(0,"d","four") && !send(1,"D","four"));
    assert(first(0)=='d' && first(1)=='D' && !on_sd(slot[1]));
    assert(!otakulink_sprite_reset() && !otakulink_sprite_exists());
}
'''
with TemporaryDirectory() as d:
    subprocess.run(['cc','-std=c11','-x','c','-','-o','test'],cwd=d,input=code.encode(),check=True)
    subprocess.run(['./test'],cwd=d,check=True)
print('PASS pet legacy, interleaved requests, full flash, no SD, SD, failed commit, move back, reset')
