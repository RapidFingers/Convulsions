/* Файловый ввод-вывод: синхронный ABI + платформенные async-обёртки. */
#ifndef CVNRT_FILE_H
#define CVNRT_FILE_H

#include "cvnrt.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Открытие файла. mode: "r", "w", "a", "r+", "w+", "a+" (+ необязательный 'b').
   open_async на платформах без асинхронного backend'а возвращает CVN_ERR_IO. */
cvn_result_ptr cvn_file_open(cvn_allocator a, cvn_string path, cvn_string mode);
cvn_result_ptr cvn_file_open_async(cvn_allocator a, cvn_string path,
                                   cvn_string mode);

/* Чтение: 0 байт = EOF (не ошибка). Запись: 0 байт допустима.
   flush — сброс на диск (fsync/FlushFileBuffers). */
cvn_result_i64 cvn_file_read(void *state, void *buf, int64_t max_bytes);
cvn_error      cvn_file_write(void *state, void *buf, int64_t len);
cvn_error      cvn_file_seek(void *state, int64_t offset);
int64_t        cvn_file_tell(void *state);
cvn_error      cvn_file_flush(void *state);

/* close — логическое закрытие (отменяет операции в полёте);
   free — закрытие + освобождение состояния (держится, пока живы операции). */
cvn_error      cvn_file_close(void *state);
void           cvn_file_free(void *state);

cvn_error      cvn_file_remove(cvn_string path);

/* Диагностика и тесты: сколько асинхронных операций сейчас в полёте. */
int64_t        cvn_file_pending(void);

#ifdef __cplusplus
}
#endif

#endif /* CVNRT_FILE_H */
