/* Логирование: неблокирующая запись в кольцо + поток-logger.
 *
 * Вызов log_* не выполняет ввод-вывод: запись копируется в статическое кольцо
 * под коротким мьютексом, выводит отдельный поток. При переполнении запись
 * отбрасывается и учитывается в cvn_log_dropped().
 */
#ifndef CVNRT_LOG_H
#define CVNRT_LOG_H

#include "cvnrt.h"

#ifdef __cplusplus
extern "C" {
#endif

enum {
  CVN_LOG_TRACE = 0,
  CVN_LOG_DEBUG = 1,
  CVN_LOG_INFO = 2,
  CVN_LOG_WARN = 3,
  CVN_LOG_ERROR = 4,
  CVN_LOG_OFF = 5
};

int32_t cvn_log_get_level(void);
void    cvn_log_set_level(int32_t level);

/* spec: "stderr" | "stdout" | "file:<путь>" | "none".
   При ошибке открытия файла возвращает CVN_ERR_IO, приёмник не меняется. */
cvn_error cvn_log_set_target(cvn_string spec);

/* Принудительно включает/выключает цвета (в обход автоопределения TTY). */
void cvn_log_set_colors(bool on);
void cvn_log_set_timestamps(bool on);

bool cvn_log_enabled(int32_t level);

/* Запись сообщения: три части склеиваются без промежуточной аллокации. */
void cvn_log_write(int32_t level, cvn_string tag,
                   cvn_string a, cvn_string b, cvn_string c);

/* Access-log: TIMESTAMP METHOD TARGET STATUS LATENCYms.
 * Не зависит от log level; использует общий target/queue/flush; timestamp
 * всегда UTC-секунды без миллисекунд; управляющие байты заменяются. */
void cvn_log_access(cvn_string method, cvn_string target,
                    int64_t status, int64_t latency_ms);

int64_t cvn_log_dropped(void);

/* Блокирующий: ждёт, пока очередь будет выведена. */
void cvn_log_flush(void);

/* Идемпотентно: дочищает очередь, останавливает поток, закрывает приёмник. */
void cvn_log_shutdown(void);

#ifdef __cplusplus
}
#endif

#endif /* CVNRT_LOG_H */
