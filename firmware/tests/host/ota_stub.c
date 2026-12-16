#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <stdatomic.h>
#include <assert.h>
#include "ota.h"
#include "esp_err.h"
#include "esp_log.h"
#include "esp_random.h"
#include "mbedtls/sha256.h"

typedef int portMUX_TYPE, nvs_handle_t, QueueHandle_t, esp_ota_handle_t;
typedef struct { int size; } esp_partition_t;
typedef struct { uint8_t magic,pad[11]; uint16_t chip_id; uint8_t rest[10]; } esp_image_header_t;
typedef struct { uint32_t magic_word, pad[3]; char version[32], project_name[32]; } esp_app_desc_t;
#define ESP_IMAGE_HEADER_MAGIC 0xe9
#define CONFIG_IDF_FIRMWARE_CHIP_ID 9
#define ESP_APP_DESC_MAGIC_WORD 0xabcd5432
#define portMUX_INITIALIZER_UNLOCKED 0
#define taskENTER_CRITICAL(...)
#define taskEXIT_CRITICAL(...)
#define nvs_set_str(...) 0
#define nvs_set_blob(...) 0
#define nvs_commit(...) 0
#define esp_ota_abort(...)
#define esp_ota_begin(t,mode,w) (*(w)=1,0)
#define esp_ota_write(w,p,n) (assert(n<=4096),0)
#define esp_ota_end(w) invalid
#define esp_ota_set_boot_partition(t) (boots++,0)
#define esp_timer_get_time() (clock_ms*1000)
#define esp_app_get_description() (&current)
static esp_app_desc_t current={.project_name="otakulink_JC4827W543_v1",.version="0.9.0+0"};
static int64_t clock_ms;
static int boots, invalid, trial;
#include <setjmp.h>
static jmp_buf reset;
static int confirmed, rollback;
#define esp_task_wdt_reset()
#define pdMS_TO_TICKS(t) t
#define vTaskDelay(t) (clock_ms+=(t))
#define esp_ota_mark_app_valid_cancel_rollback() (confirmed++,invalid)
#define esp_ota_mark_app_invalid_rollback_and_reboot() (rollback++)
#define esp_restart() longjmp(reset,1)
#define esp_timer_stop(t)
#define esp_task_wdt_delete(t)
#include "logic.h"

static void test_trial(void)
{
    for (int scenario=0; scenario<4; ++scenario) {
        trial=1;frame=poll_started=false;clock_ms=0;
        confirmed=rollback=0;
        invalid=scenario==2;
        if(scenario!=0)ota_first_frame();
        if(scenario!=1)ota_poll_started();
        if(!setjmp(reset)) {
            ota_ready();
            assert(scenario==3 && confirmed==1 && !rollback && view.phase==SUCCESS);
        } else {
            assert(scenario<3 && rollback==1 && view.phase==FAILED);
            if(scenario!=2)assert(!confirmed && clock_ms<=30000);
        }
    }
    phase(IDLE,"");
}

int main(void)
{
    test_trial();
    esp_partition_t standby={1638400};
    target=&standby;
    strcpy(id,"98a316e3f7e8");
    uint32_t peer=1;
    char op[16];
    unsigned n;
    static uint8_t buf[CHUNK+72];
    while(scanf("%15s %u",op,&n)==2) {
        assert(getchar()=='\n' && n<=sizeof(buf) && fread(buf,1,n,stdin)==n);
        cJSON *r=cJSON_CreateObject();
        const char *err=NULL;
        if(!strcmp(op,"tick")) { clock_ms+=atoi((char*)buf);expire_pair();check_timeout(); }
        else if(!strcmp(op,"invalid")) invalid=!invalid;
        else if(!strcmp(op,"move")) peer++;
        else err=command(peer,op,buf,n,r);
        if(err)cJSON_AddStringToObject(r,"error",err);
        // Only this test harness has access to the display's code.
        cJSON_AddNumberToObject(r,"screen",view.pin);
        cJSON_AddNumberToObject(r,"boots",boots);
        cJSON_AddStringToObject(r,"state",phases[view.phase]);
        char *s=cJSON_PrintUnformatted(r);
        puts(s);fflush(stdout);free(s);cJSON_Delete(r);
    }
}
