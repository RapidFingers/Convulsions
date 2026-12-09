/* TLS-транспорт для сокетов (mbedtls): сервер и клиент поверх cvnrt_net.
 *
 * Сеть не знает про mbedtls: при инициализации этот юнит регистрирует хуки
 * (cvn_net_set_tls_hooks), и дальше cvn_net_* сами направляют чтение/запись
 * в TLS, если у сокета поле `tls` не NULL. Поэтому core/fiber/http и core/fiber/router
 * работают через TLS без изменений.
 *
 * Ввод-вывод — на наших же асинхронных операциях: колбэки mbedtls паркуют
 * фиберу до завершения overlapped-операции, для mbedtls это «блокирующий»
 * транспорт (WANT_READ/WANT_WRITE не нужны).
 */
#ifndef CVNRT_TLS_H
#define CVNRT_TLS_H

#include "cvnrt_net.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Инициализация ролей (идемпотентно). Пути — PEM-файлы. */
cvn_error cvn_tls_server_init(cvn_string cert_file, cvn_string key_file);
cvn_error cvn_tls_client_init(cvn_string ca_file, bool verify);

/* Серверный handshake на уже принятом TCP-соединении (меняет s на месте). */
cvn_error cvn_tls_accept(cvn_socket *s);
/* Клиентский handshake поверх cvn_net_connect; host — для SNI и проверки имени. */
cvn_error cvn_tls_upgrade_client(cvn_socket *s, cvn_string host);

bool       cvn_tls_active(cvn_socket s);
cvn_string cvn_tls_version(cvn_socket s);   /* "TLSv1.2"/"TLSv1.3" или "" */
cvn_string cvn_tls_cipher(cvn_socket s);    /* имя шифра или "" */
cvn_string cvn_tls_peer_name(cvn_socket s); /* subject пира или "" */

/* Текст последней ошибки TLS (для логов и тестов); "" если не было. */
cvn_string cvn_tls_last_error(void);

#ifdef __cplusplus
}
#endif

#endif /* CVNRT_TLS_H */
