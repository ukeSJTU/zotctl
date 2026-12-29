#include <moonbit.h>
#include <stdio.h>
#include <errno.h>
#include <stdlib.h>
#include <string.h>

MOONBIT_FFI_EXPORT int32_t zotctl_terminal_pair(void) {
    const char *pair = getenv("FIXTURE_TERMINALS");
    if (!pair) return -1;
    return !strcmp(pair, "both");
}

// This translation unit replaces the entire OS adapter in a temporary build.
MOONBIT_FFI_EXPORT int32_t zotctl_fixture_identity(void) { return 731; }

MOONBIT_FFI_EXPORT moonbit_bytes_t zotctl_credential_load(moonbit_bytes_t service,moonbit_bytes_t account) {
    const char *slot=getenv("FIXTURE_LOAD");
    FILE *log=fopen("reads","ab");
    if (log) {fputc(strlen((char*)account)==512?'L':'r',log);fclose(log);}
    if (slot && !strcmp((char*)service,"zotctl.local.v1") && !strcmp((char*)account,"413a31")) {
        if (!strcmp(slot,"persist")) {
            FILE *f=fopen("slot-A","rb");
            if (!f) return moonbit_make_bytes(0,0);
            int valid=fgetc(f)=='2'; fclose(f);
            if (!valid) return moonbit_make_bytes(1,0);
            moonbit_bytes_t b=moonbit_make_bytes(19,0);
            b[0]=15; memcpy(b+4,"SyntheticSecond",15); return b;
        }
        if (!strcmp(slot,"locked") || !strcmp(slot,"duplicate") || !strcmp(slot,"error"))
            return moonbit_make_bytes(1,0);
        if (!strcmp(slot,"empty")) return moonbit_make_bytes(4,0);
        if (!strcmp(slot,"nul") || !strcmp(slot,"unicode") || !strcmp(slot,"short")) {
            moonbit_bytes_t b=moonbit_make_bytes(7,0);
            b[0]=!strcmp(slot,"short")?4:3; b[4]='A'; b[6]='Z';
            b[5]=!strcmp(slot,"nul")?0:!strcmp(slot,"unicode")?255:'B';
            return b;
        }
    }
    if (slot && !strcmp(slot,"A") && !strcmp((char*)service,"zotctl.local.v1") && !strcmp((char*)account,"413a31")) {
        moonbit_bytes_t b=moonbit_make_bytes(17,0);
        b[0]=13;
        memcpy(b+4,"RestoredOnlyA",13);
        return b;
    }
    return moonbit_make_bytes(0,0);
}

static int record(const char *name, moonbit_bytes_t service, moonbit_bytes_t account) {
    FILE *log = fopen(name, "ab");
    if (!log) return 0;
    int ok = fprintf(log, "%s/%s\n", (char *)service, (char *)account) > 0;
    return !fclose(log) && ok;
}

static const char *marker(const char *account) {
    if (!strcmp(account, "413a31")) return "cleared-A";
    if (!strcmp(account, "423a31")) return "cleared-B";
    return NULL;
}

MOONBIT_FFI_EXPORT int32_t zotctl_credential_clear(moonbit_bytes_t service,
                                                 moonbit_bytes_t account) {
    if (!record("clears", service, account)) return -1;
    const char *path = marker((char *)account);
    if (path) {
        FILE *file = fopen(path, "wb");
        return file && !fclose(file) ? 0 : -1;
    }
    if (!strcmp((char *)account, "6c6f636b6564")) return -2;
    if (!strcmp((char *)account, "756e6b6e6f776e")) return -3;
    if (strlen((char *)account) == 512 || !strcmp((char *)account, "613a31")) return 0;
    return -1;
}

MOONBIT_FFI_EXPORT int32_t zotctl_credential_save(moonbit_bytes_t service,
                                                moonbit_bytes_t account,
                                                moonbit_bytes_t key, int32_t replace) {
    if (getenv("FIXTURE_LOAD")) {
        FILE *log=fopen("writes","ab");
        if (!log) return -1;
        if (getenv("FIXTURE_LATE")) {
            FILE *other=fopen("slot-A","wb");
            if (!other) {fclose(log);return -1;}
            fputc('1',other); fclose(other);
        }
        fputc('w',log); fclose(log);
        if (!replace && getenv("FIXTURE_LATE")) return -1;
        if (strcmp((char*)key,"SyntheticSecond") || strcmp((char*)account,"413a31") ||
            strcmp((char*)service,"zotctl.local.v1") || getenv("FIXTURE_FAIL")) return -1;
        FILE *f=fopen("slot-A","wb");
        if (!f) return -1;
        fputc('2',f); return fclose(f)?-1:1;
    }
    const char *expected = getenv("FIXTURE_REPLACE") ? "SyntheticSecond" : "SyntheticFirst";
    int match = !strcmp((char *)key, expected);
    int result = !match ? 0 : getenv("FIXTURE_FAIL") ? -1 :
                 getenv("FIXTURE_UNKNOWN") ? -2 : getenv("FIXTURE_DUPLICATE") ? -3 : 1;
    const char *path = marker((char *)account);
    if (result == 1 && path && remove(path) && errno != ENOENT) result = 0;
    FILE *log = fopen("comparisons", "ab");
    if (!log) return 0;
    fprintf(log, "%d:%d\n", match, result);
    fclose(log);
    return record("stores", service, account) ? result : 0;
}

MOONBIT_FFI_EXPORT int32_t zotctl_credential_status(moonbit_bytes_t service,
                                                  moonbit_bytes_t account) {
    if (getenv("FIXTURE_LOAD")) return getenv("FIXTURE_RACE")?1:0;
    if (!record("lookups", service, account)) return -1;
    const char *path = marker((char *)account);
    if (path) {
        FILE *file = fopen(path, "rb");
        if (!file) return 1;
        fclose(file);
        return 0;
    }
    if (!strcmp((char *)account, "613a31")) return 0;
    return -1;
}
