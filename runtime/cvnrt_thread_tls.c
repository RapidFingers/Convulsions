/* Поток-локальные блоки (Win32 TLS).
 *
 * Один индекс TLS на процесс, внутри — массив указателей на блоки модулей
 * (лениво создаются через calloc(nil)). Модули runtime получают свои блоки
 * через cvn_thread_tls_get(), поэтому не нужны ни emutls (__emutls_v.* /
 * __emutls_get_address), ни libwinpthread. TlsGetValue/TlsSetValue привязаны
 * к потоку и переживают SwitchToFiber (в отличие от Fls* — FLS привязан к
 * фибре). Деструктора у TLS нет: потоки, создаваемые рантаймом, вызывают
 * cvn_thread_tls_cleanup() перед завершением; у остальных блоки живут до
 * конца процесса. */
#define _WIN32_WINNT 0x0601
#include "cvnrt_thread_tls.h"

#ifdef _WIN32
#include <windows.h>
#include <stdlib.h>

typedef struct cvnrt_thread_tls_block {
  void *areas[CVN_TLS_SLOT_COUNT];
} cvnrt_thread_tls_block;

static DWORD g_tls_index = TLS_OUT_OF_INDEXES;
static INIT_ONCE g_tls_once = INIT_ONCE_STATIC_INIT;

static BOOL CALLBACK tls_index_init(PINIT_ONCE once, PVOID param, PVOID *ctx) {
  (void)once;
  (void)param;
  (void)ctx;
  g_tls_index = TlsAlloc();
  return g_tls_index != TLS_OUT_OF_INDEXES;
}

static int tls_index_ready(void) {
  if (!InitOnceExecuteOnce(&g_tls_once, tls_index_init, NULL, NULL))
    return 0;
  return g_tls_index != TLS_OUT_OF_INDEXES;
}

static cvnrt_thread_tls_block *tls_block_get(void) {
  cvnrt_thread_tls_block *b;
  if (!tls_index_ready())
    return NULL;
  b = (cvnrt_thread_tls_block *)TlsGetValue(g_tls_index);
  if (b == NULL) {
    b = (cvnrt_thread_tls_block *)calloc(1, sizeof *b);
    if (b == NULL)
      return NULL;
    if (!TlsSetValue(g_tls_index, b)) {
      free(b);
      return NULL;
    }
  }
  return b;
}

void *cvn_thread_tls_get(int id, size_t size) {
  cvnrt_thread_tls_block *b;
  void *p;
  if (id < 0 || id >= (int)CVN_TLS_SLOT_COUNT || size == 0)
    return NULL;
  b = tls_block_get();
  if (b == NULL)
    return NULL;
  p = b->areas[id];
  if (p == NULL) {
    p = calloc(1, size);
    if (p == NULL)
      return NULL;
    b->areas[id] = p;
  }
  return p;
}

void *cvn_thread_tls_peek(int id) {
  cvnrt_thread_tls_block *b;
  if (id < 0 || id >= (int)CVN_TLS_SLOT_COUNT)
    return NULL;
  if (!tls_index_ready())
    return NULL;
  b = (cvnrt_thread_tls_block *)TlsGetValue(g_tls_index);
  return b != NULL ? b->areas[id] : NULL;
}

void cvn_thread_tls_cleanup(void) {
  cvnrt_thread_tls_block *b;
  int i;
  if (!tls_index_ready())
    return;
  b = (cvnrt_thread_tls_block *)TlsGetValue(g_tls_index);
  if (b == NULL)
    return;
  for (i = 0; i < (int)CVN_TLS_SLOT_COUNT; i++) {
    if (b->areas[i] != NULL)
      free(b->areas[i]);
  }
  free(b);
  (void)TlsSetValue(g_tls_index, NULL);
}

#else /* POSIX: модули используют _Thread_local напрямую */

void *cvn_thread_tls_get(int id, size_t size) {
  (void)id;
  (void)size;
  return NULL;
}

void *cvn_thread_tls_peek(int id) {
  (void)id;
  return NULL;
}

void cvn_thread_tls_cleanup(void) {}

#endif /* _WIN32 */
