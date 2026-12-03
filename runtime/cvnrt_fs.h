/* Файловая система: каталоги, метаданные, перемещение и path-хелперы.
 *
 * Операции синхронные: блокируют текущий воркер, как синхронный cvn_file_*.
 * Пути — UTF-8; на Windows преобразуются в UTF-16 и вызывают wide-API.
 */
#ifndef CVNRT_FS_H
#define CVNRT_FS_H

#include "cvnrt.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Создать каталог. recursive: недостающие родители создаются, существующий
   каталог считается успехом; иначе существующий — ошибка. */
cvn_error         cvn_fs_mkdir(cvn_string path, bool recursive);

/* Удалить пустой каталог. */
cvn_error         cvn_fs_rmdir(cvn_string path);

/* Удалить файл или симлинк (каталог — ошибка). На Windows снимает read-only. */
cvn_error         cvn_fs_remove(cvn_string path);

/* Переименовать/переместить файл или каталог. dst не должен существовать;
   кросс-томовое перемещение не поддерживается. */
cvn_error         cvn_fs_move(cvn_string src, cvn_string dst);

/* Потоковый обход каталога: имена отсортированы, "." и ".." пропущены.
   next возвращает CVN_ERR_EOF в конце. kind/size относятся к последнему
   выданному имени. */
cvn_result_ptr    cvn_fs_dir_open(cvn_allocator a, cvn_string path);
cvn_result_string cvn_fs_dir_next(void *state);
int64_t           cvn_fs_dir_kind(void *state);
int64_t           cvn_fs_dir_size(void *state);
int64_t           cvn_fs_dir_count(void *state);
void              cvn_fs_dir_free(void *state);

/* Метаданные пути. follow: раскрывать ли симлинк (stat vs lstat).
   Виды: 1 — файл, 2 — каталог, 3 — симлинк, 4 — прочее. */
cvn_result_i64    cvn_fs_stat_kind(cvn_string path, bool follow);
cvn_result_i64    cvn_fs_stat_size(cvn_string path, bool follow);
cvn_result_i64    cvn_fs_stat_mtime(cvn_string path, bool follow);

/* pathJoin с нативным разделителем; pathBase — последний компонент.
   Возвращают владеющую строку. */
cvn_result_string cvn_fs_path_join(cvn_allocator a, cvn_string base,
                                   cvn_string name);
cvn_result_string cvn_fs_path_base(cvn_allocator a, cvn_string path);

#ifdef __cplusplus
}
#endif

#endif /* CVNRT_FS_H */
