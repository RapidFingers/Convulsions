/* Тестовая разделяемая библиотека для {.dynlib.} и core/dynlib.
 * Символы экспортируются явно: на Windows без dllexport MinGW-линковщик
 * может их спрятать. */
#include <stdint.h>

#if defined(_WIN32)
#define CVN_PROBE_EXPORT __declspec(dllexport)
#else
#define CVN_PROBE_EXPORT __attribute__((visibility("default")))
#endif

CVN_PROBE_EXPORT int32_t dynlib_add(int32_t a, int32_t b) {
  return a + b;
}

CVN_PROBE_EXPORT void dynlib_bump(int32_t *v) {
  if (v != 0)
    *v = *v + 1;
}

CVN_PROBE_EXPORT const char *dynlib_name(void) {
  return "cvn-dynlib-lib";
}
