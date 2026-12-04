/* WaitGroup/Cancel для graceful shutdown без глобальных переменных. */
#ifndef CVNRT_SYNC_H
#define CVNRT_SYNC_H

#include "cvnrt.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct cvn_waitgroup cvn_waitgroup;

cvn_waitgroup *cvn_waitgroup_new(void);
void           cvn_waitgroup_free(cvn_waitgroup *wg);
void           cvn_waitgroup_add(cvn_waitgroup *wg, int32_t n);
void           cvn_waitgroup_done(cvn_waitgroup *wg);
int32_t        cvn_waitgroup_count(cvn_waitgroup *wg);
/* ms < 0 — ждать бесконечно; возвращает true, если count == 0. */
bool           cvn_waitgroup_wait(cvn_waitgroup *wg, int64_t ms);

typedef struct cvn_cancel cvn_cancel;

cvn_cancel *cvn_cancel_new(void);
void        cvn_cancel_free(cvn_cancel *c);
void        cvn_cancel_request(cvn_cancel *c);
bool        cvn_cancel_requested(cvn_cancel *c);

#ifdef __cplusplus
}
#endif

#endif /* CVNRT_SYNC_H */
