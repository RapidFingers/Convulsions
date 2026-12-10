/* Граница DLL: C-хост ничего не знает про язык — только про два экспорта.
 *
 * cvn_plugin_run вызывает сгенерированную функцию плагина через
 * cvn_recover_call: panic внутри плагина превращается в код ошибки и не
 * роняет процесс хоста. cvn_plugin_init вызывает cvn_lib_init() — сгенерированную
 * при --lib инициализацию (cvn_rt_init + регистрация таблицы происхождения
 * ошибок) — один раз, до первого вызова.
 *
 * Компилируется в ту же библиотеку, что и сгенерированный C: компилятор
 * получает этот файл через --extra-c (см. build.ps1/build.sh), сам выбирает
 * runtime-юниты и линкует разделяемую библиотеку. */
#include <stdint.h>

#include "cvnrt.h"
#include "cvnrt_panic.h"
#include "cvn_program.h"

#if defined(_WIN32)
#define CVN_PLUGIN_EXPORT __declspec(dllexport)
#else
#define CVN_PLUGIN_EXPORT __attribute__((visibility("default")))
#endif

/* Обёртка нужного типа для cvn_recover_call: у плагина нет ctx. */
static cvn_error call_plugin(void *ctx) {
  (void)ctx;
  return cvn_m_plugin_pluginRun();
}

CVN_PLUGIN_EXPORT int cvn_plugin_init(void) {
  /* Явная инициализация библиотеки: cvn_lib_init() (генерируется при --lib)
     вызывает cvn_rt_init и регистрирует таблицу происхождения ошибок. Без неё
     отчёт об ошибке печатается без `at file:line`. */
  cvn_lib_init();
  return 0;
}

CVN_PLUGIN_EXPORT int cvn_plugin_run(void) {
  cvn_error e = cvn_recover_call(call_plugin, NULL);
  if (e.code != CVN_OK) {
    cvn_rt_report_error(e);
    return (int)e.code;
  }
  return 0;
}
