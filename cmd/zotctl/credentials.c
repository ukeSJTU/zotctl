#include <moonbit.h>
#include <stdint.h>
#include <string.h>

typedef enum { INSPECT_LOCAL, CLEAR_LOCAL, SAVE_LOCAL } CredentialOp;

// Save, inspect or forget a single local credential. Never return a payload or a diagnostic
// from the provider. 1 = exists, 0 = explicitly absent, -1 = unavailable.
#if defined(__APPLE__)
#include <dlfcn.h>
#include <Security/Security.h>

// The caller has disabled Keychain UI. Only update an unambiguous match.
static int save_keychain(void *lib, const char *service, const char *account,
                         const char *key, void (*release)(const void *)) {
    OSStatus (*search)(CFTypeRef, SecItemClass, const SecKeychainAttributeList *,
                       SecKeychainSearchRef *) = dlsym(lib, "SecKeychainSearchCreateFromAttributes");
    OSStatus (*next)(SecKeychainSearchRef, SecKeychainItemRef *) =
        dlsym(lib, "SecKeychainSearchCopyNext");
    OSStatus (*add)(SecKeychainRef, UInt32, const char *, UInt32, const char *,
                    UInt32, const void *, SecKeychainItemRef *) =
        dlsym(lib, "SecKeychainAddGenericPassword");
    OSStatus (*modify)(SecKeychainItemRef, const SecKeychainAttributeList *,
                       UInt32, const void *) = dlsym(lib, "SecKeychainItemModifyAttributesAndData");
    if (!search || !next || !add || !modify || !release) return -1;
    SecKeychainAttribute fields[] = {
        {kSecServiceItemAttr, (UInt32)strlen(service), (void *)service},
        {kSecAccountItemAttr, (UInt32)strlen(account), (void *)account}
    };
    SecKeychainAttributeList query = {2, fields};
    SecKeychainSearchRef cursor = NULL;
    SecKeychainItemRef item = NULL, duplicate = NULL;
    int result = -1;
    if (search(NULL, kSecGenericPasswordItemClass, &query, &cursor) == 0) {
        OSStatus status = next(cursor, &item);
        if (status == errSecItemNotFound) {
            if (!add(NULL, fields[0].length, service, fields[1].length, account,
                     (UInt32)strlen(key), key, NULL)) result = 1;
        } else if (!status && item && next(cursor, &duplicate) == errSecItemNotFound) {
            if (!modify(item, NULL, (UInt32)strlen(key), key)) result = 1;
        }
    }
    if (duplicate) release(duplicate);
    if (item) release(item);
    if (cursor) release(cursor);
    return result;
}

static int credential(const char *service, const char *account, CredentialOp action, const char *key) {
    void *security = dlopen("/System/Library/Frameworks/Security.framework/Security",
                            RTLD_NOW | RTLD_LOCAL);
    if (!security) return -1;
    int32_t (*get_ui)(uint8_t *) = dlsym(security, "SecKeychainGetUserInteractionAllowed");
    int32_t (*set_ui)(uint8_t) = dlsym(security, "SecKeychainSetUserInteractionAllowed");
    int32_t (*find)(const void *, uint32_t, const char *, uint32_t, const char *,
                    uint32_t *, void **, void **) =
        dlsym(security, "SecKeychainFindGenericPassword");
    int32_t (*delete_item)(void *) = dlsym(security, "SecKeychainItemDelete");
    void (*release)(const void *) = dlsym(security, "CFRelease");
    if (action == CLEAR_LOCAL && (!delete_item || !release)) {
        dlclose(security);
        return -1;
    }
    uint8_t previous;
    int result = -1;
    if (get_ui && set_ui && find && !get_ui(&previous) && !set_ui(0)) {
        if (action == SAVE_LOCAL) {
            result = save_keychain(security, service, account, key, release);
            if (set_ui(previous)) result = -1;
            dlclose(security);
            return result;
        }
        // Request only an item reference for deletion, never password data.
        void *item = NULL;
        int32_t status = find(NULL, (uint32_t)strlen(service), service,
                              (uint32_t)strlen(account), account, NULL, NULL, action == CLEAR_LOCAL ? &item : NULL);
        if (action == CLEAR_LOCAL && !status) {
            // A second keychain could still contain the same logical item.
            if (!item || delete_item(item)) {
                status = -1;
            } else {
                status = find(NULL, (uint32_t)strlen(service), service,
                              (uint32_t)strlen(account), account, NULL, NULL, NULL);
            }
        }
        if (item) release(item);
        if (!set_ui(previous)) {
            if (status == 0) result = 1;
            if (status == -25300) result = 0; // errSecItemNotFound
        }
    }
    dlclose(security);
    return result;
}

#elif defined(_WIN32)
#include <windows.h>
#include <wincred.h>

static int credential(const char *service, const char *account, CredentialOp action, const char *key) {
    // Both components are ASCII and the encoded account contains no slash.
    WCHAR target[600];
    size_t a = strlen(service), b = strlen(account);
    if (a + b + 2 > 600) return -1;
    for (size_t i = 0; i < a; ++i) target[i] = service[i];
    target[a] = '/';
    for (size_t i = 0; i <= b; ++i) target[a+1+i] = account[i];

    HMODULE dll = LoadLibraryExW(L"advapi32.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!dll) return -1;
    if (action == SAVE_LOCAL) {
        BOOL (WINAPI *save)(PCREDENTIALW, DWORD) =
            (void *)GetProcAddress(dll, "CredWriteW");
        CREDENTIALW entry = {0};
        entry.Type = CRED_TYPE_GENERIC;
        entry.TargetName = target;
        entry.CredentialBlobSize = (DWORD)strlen(key);
        entry.CredentialBlob = (LPBYTE)key;
        entry.Persist = CRED_PERSIST_LOCAL_MACHINE;
        int result = save && save(&entry, 0) ? 1 : -1;
        FreeLibrary(dll);
        return result;
    }
    if (action == CLEAR_LOCAL) {
        BOOL (WINAPI *forget)(LPCWSTR, DWORD, DWORD) =
            (void *)GetProcAddress(dll, "CredDeleteW");
        int result = -1;
        if (forget && (forget(target, CRED_TYPE_GENERIC, 0) ||
                       GetLastError() == ERROR_NOT_FOUND)) result = 0;
        FreeLibrary(dll);
        return result;
    }
    BOOL (WINAPI *read_entry)(LPCWSTR, DWORD, DWORD, PCREDENTIALW *) =
        (void *)GetProcAddress(dll, "CredReadW");
    void (WINAPI *release)(PVOID) = (void *)GetProcAddress(dll, "CredFree");
    int result = -1;
    if (read_entry && release) {
        PCREDENTIALW entry = NULL;
        if (read_entry(target, CRED_TYPE_GENERIC, 0, &entry)) {
            // CredReadW always includes the blob. Never copy it out.
            if (entry->CredentialBlob)
                SecureZeroMemory(entry->CredentialBlob, entry->CredentialBlobSize);
            release(entry);
            result = 1;
        } else if (GetLastError() == ERROR_NOT_FOUND) {
            result = 0;
        }
    }
    FreeLibrary(dll);
    return result;
}

#elif defined(__linux__)
#include <dlfcn.h>

// Use the item API rather than a convenience store that may unlock a
// collection or pick a different item. No prompt or unlock flags.
static int save_secret(void *lib, void *schema, const char *service,
                       const char *account, const char *key,
                       void (*free_list)(void *, void (*)(void *)),
                       void (*release)(void *), void (*free_error)(void *)) {
    typedef struct Node { void *data; struct Node *next, *prev; } Node;
    void *(*attributes)(void *, ...) = dlsym(lib, "secret_attributes_build");
    void (*free_attrs)(void *) = dlsym(lib, "g_hash_table_unref");
    void *(*connect_service)(int, void *, void **) = dlsym(lib, "secret_service_get_sync");
    Node *(*search)(void *, void *, void *, int, void *, void **) =
        dlsym(lib, "secret_service_search_sync");
    void *(*get_default)(void *, const char *, int, void *, void **) =
        dlsym(lib, "secret_collection_for_alias_sync");
    int (*locked)(void *) = dlsym(lib, "secret_collection_get_locked");
    int (*item_locked)(void *) = dlsym(lib, "secret_item_get_locked");
    void *(*value_new)(const char *, intptr_t, const char *) = dlsym(lib, "secret_value_new");
    void (*value_unref)(void *) = dlsym(lib, "secret_value_unref");
    int (*set)(void *, void *, void *, void **) = dlsym(lib, "secret_item_set_secret_sync");
    void *(*create)(void *, void *, void *, const char *, void *, int, void *, void **) =
        dlsym(lib, "secret_item_create_sync");
    const char *(*object_path)(void *) = dlsym(lib, "g_dbus_proxy_get_object_path");
    if (!attributes || !free_attrs || !connect_service || !search || !get_default ||
        !locked || !item_locked || !value_new || !value_unref || !set || !create ||
        !object_path) return -1;

    int result = -1;
    void *err = NULL, *collection = NULL, *item = NULL, *value = NULL;
    Node *matches = NULL;
    void *attrs = attributes(schema, "service", service, "account", account, NULL);
    if (!attrs) return -1;
    void *bus = connect_service(0, NULL, &err);
    if (!bus || err) goto done;
    // SECRET_SEARCH_ALL, without SECRET_SEARCH_UNLOCK or LOAD_SECRETS.
    matches = search(bus, schema, attrs, 1 << 1, NULL, &err);
    if (err || (matches && matches->next)) goto done;
    value = value_new(key, -1, "text/plain");
    if (!value) goto done;
    if (matches) {
        if (!item_locked(matches->data) && set(matches->data, value, NULL, &err) && !err)
            result = 1;
    } else {
        collection = get_default(bus, "default", 0, NULL, &err);
        if (!collection || err || locked(collection)) goto done;
        item = create(collection, schema, attrs, "Zotctl local permission", value,
                      0, NULL, &err);
        if (item && !err) result = 1;
    }
    // Another client may have created a matching record since the first
    // lookup. Verify uniqueness and object identity without loading secrets.
    if (result == 1) {
        result = -1;
        const char *written = object_path(item ? item : matches->data);
        Node *check = search(bus, schema, attrs, 1 << 1, NULL, &err);
        if (!err && check && !check->next && !item_locked(check->data)) {
            const char *found = object_path(check->data);
            if (written && found && !strcmp(written, found)) result = 1;
        }
        if (check) free_list(check, release);
    }
done:
    if (item) release(item);
    if (collection) release(collection);
    if (value) value_unref(value);
    if (matches) free_list(matches, release);
    if (bus) release(bus);
    if (err) free_error(err);
    free_attrs(attrs);
    return result;
}

static int credential(const char *service, const char *account, CredentialOp action, const char *key) {
    // libsecret is optional. Keep the module loaded for GLib's registered
    // types. Search metadata only: no UNLOCK or LOAD_SECRETS flags.
    static void *lib;
    if (!lib) lib = dlopen("libsecret-1.so.0", RTLD_NOW | RTLD_LOCAL);
    if (!lib) return -1;
    void *(*schema_new)(const char *, int, ...) = dlsym(lib, "secret_schema_new");
    void (*unref)(void *) = dlsym(lib, "secret_schema_unref");
    void *(*search)(const void *, int, void *, void **, ...) =
        dlsym(lib, "secret_password_search_sync");
    void (*free_list)(void *, void (*)(void *)) = dlsym(lib, "g_list_free_full");
    void (*free_object)(void *) = dlsym(lib, "g_object_unref");
    void (*free_error)(void *) = dlsym(lib, "g_error_free");
    if (!schema_new || !unref || !search || !free_list || !free_object || !free_error)
        return -1;
    void *schema = schema_new("org.zotctl.Local", 0, "service", 0, "account", 0, NULL);
    if (!schema) return -1;
    if (action == SAVE_LOCAL) {
        int result = save_secret(lib, schema, service, account, key,
                                 free_list, free_object, free_error);
        unref(schema);
        return result;
    }
    void *error = NULL;
    if (action == CLEAR_LOCAL) {
        int (*forget)(const void *, void *, void **, ...) =
            dlsym(lib, "secret_password_clear_sync");
        if (!forget) {
            unref(schema);
            return -1;
        }
        // A false return without an error can mean there was no match.
        // Even successful removal can leave locked entries: check metadata.
        forget(schema, NULL, &error, "service", service, "account", account, NULL);
        if (error) {
            free_error(error);
            unref(schema);
            return -1;
        }
    }
    void *matches = search(schema, 0, NULL, &error,
                           "service", service, "account", account, NULL);
    int result = error ? -1 : matches ? 1 : 0;
    if (matches) free_list(matches, free_object);
    if (error) free_error(error);
    unref(schema);
    return result;
}
#else
static int credential(const char *service, const char *account, CredentialOp action, const char *key) { return -1; }
#endif

#ifndef _WIN32
#include <unistd.h>
#endif

MOONBIT_FFI_EXPORT int32_t zotctl_terminal_pair(void) {
#ifdef _WIN32
    DWORD mode;
    return GetConsoleMode(GetStdHandle(STD_INPUT_HANDLE), &mode) &&
           GetConsoleMode(GetStdHandle(STD_ERROR_HANDLE), &mode);
#else
    return isatty(STDIN_FILENO) == 1 && isatty(STDERR_FILENO) == 1;
#endif
}

MOONBIT_FFI_EXPORT int32_t zotctl_credential_status(moonbit_bytes_t service,
                                                  moonbit_bytes_t account) {
    return credential((const char *)service, (const char *)account, INSPECT_LOCAL, NULL);
}

MOONBIT_FFI_EXPORT int32_t zotctl_credential_clear(moonbit_bytes_t service,
                                                 moonbit_bytes_t account) {
    return credential((const char *)service, (const char *)account, CLEAR_LOCAL, NULL);
}

MOONBIT_FFI_EXPORT int32_t zotctl_credential_save(moonbit_bytes_t service,
                                                moonbit_bytes_t account,
                                                moonbit_bytes_t key) {
    return credential((const char *)service, (const char *)account, SAVE_LOCAL, (const char *)key);
}
