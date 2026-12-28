#include <moonbit.h>
#include <stdio.h>
#include <string.h>

// This translation unit replaces the entire OS adapter in a temporary build.
MOONBIT_FFI_EXPORT int32_t zotctl_fixture_identity(void) { return 731; }

MOONBIT_FFI_EXPORT int32_t zotctl_credential_status(moonbit_bytes_t service,
                                                  moonbit_bytes_t account) {
    FILE *log = fopen("lookups", "ab");
    if (!log) return -1;
    fprintf(log, "%s/%s\n", (char *)service, (char *)account);
    fclose(log);
    if (!strcmp((char *)account, "413a31")) return 1;
    if (!strcmp((char *)account, "613a31")) return 0;
    return -1;
}
