/* Тестовый шов TLS: обрыв соединения без close_notify. */
#ifndef CVNRT_TLS_INTERNAL_H
#define CVNRT_TLS_INTERNAL_H

#include "cvnrt_tls.h"

/* Освобождает TLS-состояние, НЕ отправляя close_notify, и обнуляет s->tls.
   fd закрывает вызывающий через cvn_net_close. Только для тестов. */
void cvn_tls_test_abort(cvn_socket *s);

#endif /* CVNRT_TLS_INTERNAL_H */
