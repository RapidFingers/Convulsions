/* Регулярные выражения: Thompson NFA (Pike VM), линейное время поиска.
 *
 * Компиляция один раз: шаблон -> программа инструкций + рабочая память.
 * Поиск не аллоцирует. Работает с байтами (UTF-8 строка — это байты;
 * для юникод-классов нужен рунный режим, его пока нет).
 *
 * Лимиты (нарушение — ошибка компиляции):
 *   программа <= CVN_RE_MAX_PROGRAM, групп <= CVN_RE_MAX_GROUPS,
 *   вложенность <= CVN_RE_MAX_DEPTH, шаблон <= CVN_RE_MAX_PATTERN,
 *   повтор {n,m}: n,m <= CVN_RE_MAX_REPEAT.
 */
#ifndef CVNRT_REGEX_H
#define CVNRT_REGEX_H

#include "cvnrt.h"

#ifdef __cplusplus
extern "C" {
#endif

#define CVN_RE_MAX_PROGRAM 512
#define CVN_RE_MAX_GROUPS 8
#define CVN_RE_MAX_DEPTH 64
#define CVN_RE_MAX_PATTERN 4096
#define CVN_RE_MAX_REPEAT 1000

/* Компиляция. Ошибка синтаксиса/лимитов: CVN_ERR_INVALID,
   payload = позиция в шаблоне (0-based), 0 — некорректный аргумент. */
cvn_result_ptr cvn_regex_compile(cvn_allocator a, cvn_string pattern);
void           cvn_regex_free(void *state);

/* Поиск с позиции from (0 <= from <= text.len). true — найдено;
   смещения и группы сохраняются в состоянии (см. аксессоры). */
bool           cvn_regex_search(void *state, cvn_string text, int64_t from);
/* Полное совпадение всей строки. */
bool           cvn_regex_matches(void *state, cvn_string text);

int64_t        cvn_regex_start(void *state);
int64_t        cvn_regex_end(void *state);
int64_t        cvn_regex_group_count(void *state);
int64_t        cvn_regex_group_start(void *state, int64_t i); /* -1 — нет */
int64_t        cvn_regex_group_end(void *state, int64_t i);   /* -1 — нет */

/* Копии текста последнего совпадения/группы (аллокатор вызывающего). */
cvn_result_string cvn_regex_text(cvn_allocator a, void *state, cvn_string text);
cvn_result_string cvn_regex_group_text(cvn_allocator a, void *state,
                                       cvn_string text, int64_t i);

/* -1 — шаблон корректен, иначе позиция первой ошибки. */
int64_t        cvn_regex_error_at(cvn_allocator a, cvn_string pattern);

#ifdef __cplusplus
}
#endif

#endif /* CVNRT_REGEX_H */
