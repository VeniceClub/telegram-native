#ifndef TELEGRAM_LEGACY_KEYCHAIN_H
#define TELEGRAM_LEGACY_KEYCHAIN_H

#include <stdbool.h>
#include <stdint.h>

int32_t telegram_keychain_begin_quiet(bool *previous);
void telegram_keychain_end_quiet(bool previous);

#endif
