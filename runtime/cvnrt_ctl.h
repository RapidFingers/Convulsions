/* Внутренний контракт контура наблюдения (CVN_SNAPSHOT_ENABLE=1).
 *
 * Файл-триггер cvnctl.json, PID-файл, реестр аллокаторов и общие помощники
 * для снимков памяти/производительности. Публичный ABI для core/diag —
 * объявления cvn_diag_* и cvn_rt_observe_init в cvnrt.h.
 */
#ifndef CVNRT_CTL_H
#define CVNRT_CTL_H

#include "cvnrt.h"

#include <stdio.h>

#ifdef __cplusplus
extern "C" {
#endif

enum {
  CVN_CTL_REG_TRACKING = 1,
  CVN_CTL_REG_ARENA = 2,
  CVN_CTL_REG_FIXED = 3,
  CVN_CTL_REG_STACK = 4,
  CVN_CTL_REG_PAGE = 5,
  CVN_CTL_REG_LIMIT = 6
};

/* mode 0 — накопить totals; mode 1 — записать JSON-объект в f (first
   управляет запятой в массиве). Регистрируется модулем-владельцем состояния
   (trackingAllocator/arenaAllocator); реестр не разыменовывает state сам. */
typedef void (*cvn_ctl_reg_visit_fn)(void *state, int mode, FILE *f, int *first,
                                     cvn_mem_totals *totals);

void cvn_ctl_register_allocator(int kind, void *state,
                                cvn_ctl_reg_visit_fn visit);
void cvn_ctl_unregister_allocator(int kind, void *state);
void cvn_ctl_visit_allocators(int kind, cvn_ctl_reg_visit_fn visit,
                              int mode, FILE *f, int *first,
                              cvn_mem_totals *totals);
int cvn_ctl_registry_count(int kind);

const char *cvn_ctl_phase(void);
void cvn_ctl_report_path(char *out, size_t cap, const char *name);
void cvn_ctl_json_str(FILE *f, const char *s);
void cvn_ctl_sanitize_label(const char *in, char *out, size_t cap);

/* Записывает cvn-mem-1.<label>.json (пустая метка — cvn-mem-1.json). */
int cvn_mem_snapshot_write(const char *label);

/* Атомарная публикация файла-снимка: временный файл tmp переименовывается в
   dst с заменой. Нужна, чтобы cvn snapshot, ждущий появления dst, никогда не
   прочитал недописанный JSON. Возвращает 0 при успехе. */
int cvn_ctl_atomic_replace(const char *tmp, const char *dst);

#ifdef __cplusplus
}
#endif

#endif /* CVNRT_CTL_H */
