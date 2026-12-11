#include "LegacyKeychain.h"
#include <Security/Security.h>

/* Existing versions stored credentials in the macOS file-based login keychain. */
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
int32_t telegram_keychain_begin_quiet(bool *previous) {
    Boolean was_allowed = false;
    OSStatus status = SecKeychainGetUserInteractionAllowed(&was_allowed);
    if (status != errSecSuccess) {
        return status;
    }
    *previous = was_allowed;
    return SecKeychainSetUserInteractionAllowed(false);
}

void telegram_keychain_end_quiet(bool previous) {
    (void)SecKeychainSetUserInteractionAllowed(previous);
}
#pragma clang diagnostic pop
