/*
 * cvnrt.h вЂ” РјРёРЅРёРјР°Р»СЊРЅС‹Р№ СЂР°РЅС‚Р°Р№Рј Convulsions (system profile, MVP).
 *
 * ABI (0.31): РѕС€РёР±РєР° СѓРїР»РѕС‚РЅРµРЅР° РґРѕ 8 Р±Р°Р№С‚.
 *   cvn_allocator : 16 Р±Р°Р№С‚  {vtable, state}
 *   cvn_string    : 40 Р±Р°Р№С‚  {ptr, len, cap, alloc}
 *   cvn_error     : 8 Р±Р°Р№С‚   {code, origin, detail}
 */
#ifndef CVNRT_H
#define CVNRT_H

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

/* В«Р¤СѓРЅРєС†РёСЏ РЅРµ РІРѕР·РІСЂР°С‰Р°РµС‚ СѓРїСЂР°РІР»РµРЅРёРµВ» Р±РµР· РїСЂРёРІСЏР·РєРё Рє C11/C++ РІ РїСѓР±Р»РёС‡РЅС‹С…
   Р·Р°РіРѕР»РѕРІРєР°С… (cvn_panic_cstr Рё РїРѕРґРѕР±РЅС‹Рµ). */
#if !defined(CVN_NORETURN)
#  if defined(__cplusplus)
#    define CVN_NORETURN [[noreturn]]
#  elif defined(__STDC_VERSION__) && (__STDC_VERSION__ >= 201112L)
#    define CVN_NORETURN _Noreturn
#  else
#    define CVN_NORETURN
#  endif
#endif

#ifdef __cplusplus
extern "C" {
#endif

/* РљРѕРґС‹ РѕС€РёР±РѕРє; РїРѕСЂСЏРґРѕРє СЃРѕРІРїР°РґР°РµС‚ СЃ docs/DESIGN.md В§5.1. */
enum {
  CVN_OK             = 0,
  CVN_ERR_OOM        = 1,
  CVN_ERR_NO_ALLOC   = 2,
  CVN_ERR_INVALID    = 3,
  CVN_ERR_BAD_ALIGN  = 4,
  CVN_ERR_BOUNDS     = 5,
  CVN_ERR_IO         = 6,
  CVN_ERR_EOF        = 7,
  CVN_ERR_CANCELLED  = 8,
  CVN_ERR_TASK       = 9,
  CVN_ERR_CLOSED     = 10,
  CVN_ERR_WOULD_BLOCK = 11,
  CVN_ERR_TIMEOUT    = 12,
  CVN_ERR_PANIC      = 13,
  CVN_ERR_CUSTOM     = 0x1000
};

typedef struct cvn_allocator_vtable cvn_allocator_vtable;

typedef struct cvn_allocator {
  const cvn_allocator_vtable *vtable;
  void *state;
} cvn_allocator;

struct cvn_allocator_vtable {
  uint32_t abi_version;
  uint32_t flags; /* bit0: alloc Р·Р°РЅСѓР»СЏРµС‚; bit2: РїРѕС‚РѕРєРѕР±РµР·РѕРїР°СЃРµРЅ */
  const char *name;
  void *(*alloc)(void *state, size_t size, size_t align);
  void *(*realloc)(void *state, void *oldp, size_t old_size,
                   size_t new_size, size_t align);
  void  (*free)(void *state, void *p, size_t size);
  /* abi_version >= 2: РѕСЃРІРѕР±РѕР¶РґРµРЅРёРµ СЃРѕСЃС‚РѕСЏРЅРёСЏ Рё РѕС‚Р»Р°РґРѕС‡РЅС‹Рµ С‚РµРіРё. */
  void  (*destroy)(void *state);
  void  (*tag)(void *state, const char *tag, const char *where);
};

/* NUL-РёРЅРІР°СЂРёР°РЅС‚: ptr[len] == '\0', cap >= len + 1. */
typedef struct cvn_string {
  char *ptr;
  int64_t len;
  int64_t cap;
  cvn_allocator alloc;
} cvn_string;

/* UTF-16: code units uint16_t, NUL-РёРЅРІР°СЂРёР°РЅС‚ ptr[len] == 0,
   cap вЂ” СЂР°Р·РјРµСЂ Р±СѓС„РµСЂР° РІ Р±Р°Р№С‚Р°С… (>= (len + 1) * 2). */
typedef struct cvn_wstring {
  uint16_t *ptr;
  int64_t len;
  int64_t cap;
  cvn_allocator alloc;
} cvn_wstring;

/* Р’Р°Р»РёРґРЅР°СЏ РїСѓСЃС‚Р°СЏ СЃС‚СЂРѕРєР°: ptr[len] == '\0', cap = 1, Р°Р»Р»РѕРєР°С‚РѕСЂ РЅСѓР»РµРІРѕР№. */
extern const cvn_string cvn_str_empty;

/* РџСѓСЃС‚Р°СЏ UTF-16-СЃС‚СЂРѕРєР°: ptr[len] == 0, cap = 2, Р°Р»Р»РѕРєР°С‚РѕСЂ РЅСѓР»РµРІРѕР№. */
extern const cvn_wstring cvn_wstr_empty;

/* Р§Р°СЃС‚СЊ С„РѕСЂРјР°С‚РёСЂРѕРІР°РЅРЅРѕРіРѕ РІС‹РІРѕРґР°: С‚РµРєСЃС‚, С†РµР»РѕРµ, bool РёР»Рё СЃС‚СЂРѕРєР°.
   РњР°СЃСЃРёРІ С‡Р°СЃС‚РµР№ СЃРѕР±РёСЂР°РµС‚ РєРѕРґРѕРіРµРЅРµСЂР°С‚РѕСЂ `print`; Р°Р»Р»РѕРєР°С†РёР№ РЅРµС‚. */
typedef struct cvn_print_part {
  int32_t kind; /* 0 вЂ” С‚РµРєСЃС‚, 1 вЂ” int, 2 вЂ” bool, 3 вЂ” string */
  int64_t i;
  const char *ptr;
  int64_t len;
} cvn_print_part;

cvn_print_part cvn_pp_text(const char *p, int64_t n);
cvn_print_part cvn_pp_int(int64_t v);
cvn_print_part cvn_pp_bool(bool v);
cvn_print_part cvn_pp_str(cvn_string s);

/* РћС€РёР±РєР°: 8 Р±Р°Р№С‚. `origin` вЂ” РёРЅРґРµРєСЃ РІ С‚Р°Р±Р»РёС†Рµ РїСЂРѕРёСЃС…РѕР¶РґРµРЅРёСЏ (0 = РЅРµС‚),
   `detail` вЂ” 32-Р±РёС‚РЅР°СЏ РЅР°РіСЂСѓР·РєР° (errno/WinError/СЃРјРµС‰РµРЅРёРµ/0). РџРѕР»СЏ С‡РёС‚Р°СЋС‚СЃСЏ
   С‡РµСЂРµР· accessor'С‹: С‚РёРї `code` СЃСѓР¶РµРЅ РґРѕ uint16_t, РїСЂСЏРјРѕР№ РґРѕСЃС‚СѓРї РёР· СЃС‚Р°СЂРѕРіРѕ
   C-РєРѕРґР° РЅРµСЃРѕРІРјРµСЃС‚РёРј РїРѕ ABI. */
typedef struct cvn_error {
  uint16_t code;
  uint16_t origin;
  int32_t detail;
} cvn_error;

static inline int32_t cvn_error_code(cvn_error e) { return (int32_t)e.code; }
static inline uint32_t cvn_error_origin(cvn_error e) {
  return (uint32_t)e.origin;
}
static inline int32_t cvn_error_detail(cvn_error e) { return e.detail; }

/* РўР°Р±Р»РёС†Р° РїСЂРѕРёСЃС…РѕР¶РґРµРЅРёСЏ: РіРµРЅРµСЂРёСЂСѓРµС‚СЃСЏ РєРѕРјРїРёР»СЏС‚РѕСЂРѕРј, СЂРµРіРёСЃС‚СЂРёСЂСѓРµС‚СЃСЏ РїСЂРё СЃС‚Р°СЂС‚Рµ.
   РРЅРґРµРєСЃ 0 вЂ” В«РЅРµС‚ РїСЂРѕРёСЃС…РѕР¶РґРµРЅРёСЏВ» (РѕС€РёР±РєРё СЂР°РЅС‚Р°Р№РјР°: await, panic, errno). */
typedef struct cvn_errdiag {
  const char *origin;  /* "file:line" вЂ” РіРѕС‚РѕРІР°СЏ СЃС‚Р°С‚РёС‡РµСЃРєР°СЏ СЃС‚СЂРѕРєР° */
  const char *message; /* NULL вЂ” СЃС‚Р°РЅРґР°СЂС‚РЅРѕРµ СЃРѕРѕР±С‰РµРЅРёРµ РїРѕ РєРѕРґСѓ */
} cvn_errdiag;

/* Р’СЃС‚СЂРѕРµРЅРЅР°СЏ РєР°СЂС‚Р° РїСЂРѕС†РµРґСѓСЂ (cvn-map-1): Р·Р°РїРѕР»РЅСЏРµС‚СЃСЏ РєРѕРґРѕРіРµРЅРµСЂР°С‚РѕСЂРѕРј РїСЂРё
   lineMapEnabled (debug РїРѕ СѓРјРѕР»С‡Р°РЅРёСЋ, --line-map РІ release) Рё СЂРµРіРёСЃС‚СЂРёСЂСѓРµС‚СЃСЏ
   РёР· main/Р±РёР±Р»РёРѕС‚РµС‡РЅРѕР№ РёРЅРёС†РёР°Р»РёР·Р°С†РёРё. Р—Р°РїРёСЃСЊ СЃ cname == NULL вЂ” РјР°СЂРєРµСЂ РєРѕРЅС†Р°
   РјРѕРґСѓР»СЏ: addr СЃСЂР°Р·Сѓ Р·Р° РїРѕСЃР»РµРґРЅРµР№ РїСЂРѕС†РµРґСѓСЂРѕР№ РјРѕРґСѓР»СЏ. Р Р°РЅС‚Р°Р№Рј СЂР°СЃС€РёС„СЂРѕРІС‹РІР°РµС‚
   РїРѕ СЌС‚РѕР№ С‚Р°Р±Р»РёС†Рµ Р°РґСЂРµСЃР° backtrace (procedure at file:line). */
typedef struct cvn_map_proc {
  const void *addr;
  const char *cname;
  const char *file;
  int line;
} cvn_map_proc;
void cvn_rt_set_map_table(const cvn_map_proc *procs, int count);
/* n-СЏ РїСЂРѕС†РµРґСѓСЂР° РѕР±СЂР°Р·Р° (РїРѕСЂСЏРґРѕРє cgen: РјРѕРґСѓР»Рё РїРѕ РёРјРµРЅРё, РїСЂРѕС†РµРґСѓСЂС‹ РєР°Рє РІ
   РјРѕРґСѓР»Рµ); NULL, РµСЃР»Рё РєР°СЂС‚С‹ РЅРµС‚ РёР»Рё n РІРЅРµ РґРёР°РїР°Р·РѕРЅР°. РќСѓР¶РЅР° РїСЂРѕС†РµРґСѓСЂРЅС‹Рј
   С‚Р°Р№РјРµСЂР°Рј: id РІ cvn_prof_enter/exit вЂ” СЌС‚Рѕ РЅРѕРјРµСЂ РїСЂРѕС†РµРґСѓСЂС‹ РІ СЌС‚РѕР№ РєР°СЂС‚Рµ. */
const cvn_map_proc *cvn_rt_map_proc(int n);

/* Hot-allocations (РїРѕР»Рµ hotAllocations РІ cvn-stats.json): С‚РѕРї СЃР°Р№С‚РѕРІ
   Р°Р»Р»РѕРєР°С†РёР№ debug-Р°Р»Р»РѕРєР°С‚РѕСЂР° вЂ” С‡РёСЃР»Рѕ Рё Р±Р°Р№С‚С‹ Р·Р° РІСЃСЋ Р¶РёР·РЅСЊ РїСЂРѕС†РµСЃСЃР°.
   Р—Р°РїРѕР»РЅСЏРµС‚ cvn_dbg_hot_snapshot (cvnrt_debug.c, weak РІ cvnrt_stats.c). */
typedef struct cvn_stats_hot_alloc {
  const char *site;
  const char *tag;
  unsigned long long count;
  unsigned long long bytes;
} cvn_stats_hot_alloc;

/* !string */
typedef struct cvn_result_string {
  uint32_t tag;
  uint32_t _pad;
  union {
    cvn_string ok;
    cvn_error err;
  } u;
} cvn_result_string;

/* !wstring */
typedef struct cvn_result_wstring {
  uint32_t tag;
  uint32_t _pad;
  union {
    cvn_wstring ok;
    cvn_error err;
  } u;
} cvn_result_wstring;

/* !Rune (uint32_t) Рё !int вЂ” РєР°РЅРѕРЅРёС‡РµСЃРєРёРµ С‚РёРїС‹: cgen РёС… РЅРµ РґСѓР±Р»РёСЂСѓРµС‚. */
typedef struct cvn_result_u32 {
  uint32_t tag;
  uint32_t _pad;
  union {
    uint32_t ok;
    cvn_error err;
  } u;
} cvn_result_u32;

typedef struct cvn_result_i64 {
  uint32_t tag;
  uint32_t _pad;
  union {
    int64_t ok;
    cvn_error err;
  } u;
} cvn_result_i64;

/* !ptr T вЂ” СѓРєР°Р·Р°С‚РµР»СЊ (РІ C С…СЂР°РЅРёС‚СЃСЏ РєР°Рє void*, РєРѕРЅРІРµСЂСЃРёСЏ РІ T* РЅРµСЏРІРЅР°СЏ). */
typedef struct cvn_result_ptr {
  uint32_t tag;
  uint32_t _pad;
  union {
    void *ok;
    cvn_error err;
  } u;
} cvn_result_ptr;

cvn_allocator     cvn_null_allocator(void);
cvn_allocator     cvn_c_allocator(void);
cvn_allocator     cvn_page_allocator(void);
cvn_allocator     cvn_fixed_allocator(void *buf, int64_t size);
cvn_allocator     cvn_arena_allocator(cvn_allocator backing, int64_t chunk);
cvn_allocator     cvn_stack_allocator(cvn_allocator backing, int64_t size);
cvn_allocator     cvn_limit_allocator(cvn_allocator backing, int64_t limit);
cvn_allocator     cvn_debug_allocator(cvn_allocator backing);

cvn_result_ptr    cvn_alloc_bytes(cvn_allocator a, int64_t n);
cvn_result_ptr    cvn_alloc_aligned(cvn_allocator a, int64_t n, int64_t align);
cvn_result_ptr    cvn_alloc_tagged(cvn_allocator a, int64_t n, int64_t align,
                                   const char *tag, const char *where);
cvn_result_ptr    cvn_alloc_zeroed(cvn_allocator a, int64_t n);
cvn_result_ptr    cvn_realloc_bytes(cvn_allocator a, void *p, int64_t oldn,
                                    int64_t newn);
cvn_result_ptr    cvn_realloc_aligned(cvn_allocator a, void *p, int64_t oldn,
                                      int64_t newn, int64_t align);
void              cvn_free_bytes(cvn_allocator a, void *p, int64_t n);
/* free СЃ СЃР°Р№С‚РѕРј РІС‹Р·РѕРІР°: debug-Р°Р»Р»РѕРєР°С‚РѕСЂ РїРµС‡Р°С‚Р°РµС‚ РµРіРѕ РІ РѕС‚С‡С‘С‚Рµ Рѕ РїРѕРІС‚РѕСЂРЅРѕРј
 * РѕСЃРІРѕР±РѕР¶РґРµРЅРёРё. Р”Р»СЏ РѕСЃС‚Р°Р»СЊРЅС‹С… Р°Р»Р»РѕРєР°С‚РѕСЂРѕРІ where РёРіРЅРѕСЂРёСЂСѓРµС‚СЃСЏ. */
void              cvn_free_tagged(cvn_allocator a, void *p, int64_t n,
                                  const char *where);
/* РџСЂРѕРІРµСЂРєР° destroy РїРѕ Р°РґСЂРµСЃСѓ, РєРѕС‚РѕСЂС‹Р№ СѓР¶Рµ РІРµСЂРЅСѓР»СЃСЏ Р°Р»Р»РѕРєР°С‚РѕСЂСѓ. Р’С‹Р·С‹РІР°РµС‚СЃСЏ
 * С‚РѕР»СЊРєРѕ РёР· debug-СЃР±РѕСЂРєРё (СЃРј. СЃРіРµРЅРµСЂРёСЂРѕРІР°РЅРЅС‹Р№ C); РЅР° РЅРµ-debug СѓРєР°Р·Р°С‚РµР»СЏС…
 * (СЃС‚РµРє, СЃС‚Р°С‚РёРєР°) РЅРёС‡РµРіРѕ РЅРµ РґРµР»Р°РµС‚. */
void              cvn_dbg_check_destroy(void *p, const char *type_name,
                                        const char *where);
/* РљРѕРЅС‚СЂР°РєС‚ destroy: СЂРѕРІРЅРѕ РѕРґРёРЅ СЂР°Р·. Р’ debug РѕР±СЉРµРєС‚ РїРѕСЃР»Рµ СѓРЅРёС‡С‚РѕР¶РµРЅРёСЏ
 * Р·Р°РїРѕР»РЅСЏРµС‚СЃСЏ РѕС‚СЂР°РІРѕР№, Р° РІС…РѕРґ РІ destroy РїСЂРѕРІРµСЂСЏРµС‚ РµС‘ Рё Р·Р°РІРµСЂС€Р°РµС‚ РїСЂРѕС†РµСЃСЃ
 * РєРѕРґРѕРј 3. Р’ release РїСЂРѕРІРµСЂРѕРє Рё Р·Р°РїРѕР»РЅРµРЅРёСЏ РЅРµС‚: РѕР±СЉРµРєС‚ РїРѕСЃР»Рµ destroy
 * РЅРµ РёСЃРїРѕР»СЊР·СѓРµС‚СЃСЏ. */
void              cvn_dbg_destroy_site(const char *where);
void              cvn_dbg_destroy_begin(void *p, int64_t size,
                                        const char *type_name);
void              cvn_dbg_destroy_end(void *p, int64_t size,
                                      const char *type_name);

void              cvn_fixed_reset(cvn_allocator a);
void              cvn_fixed_destroy(cvn_allocator a);
void              cvn_arena_reset(cvn_allocator a);
void              cvn_arena_destroy(cvn_allocator a);
/* РўСЂР°С„РёРє arenaAllocator: Р·Р°РїСЂРѕС€РµРЅРЅС‹Рµ Р±Р°Р№С‚С‹ Рё С‡РёСЃР»Рѕ РІС‹РґРµР»РµРЅРёР№ РІСЃРµРіРѕ Рё СЃ
   РїРѕСЃР»РµРґРЅРµРіРѕ reset (РґР»СЏ РЅРµ-Р°СЂРµРЅС‹ вЂ” 0). РћС‚С‡С‘С‚ РїСЂРё reset/destroy РїРµС‡Р°С‚Р°РµС‚СЃСЏ
   РїСЂРё CVN_ARENA_STATS=1. */
int64_t           cvn_arena_traffic(cvn_allocator a);
int64_t           cvn_arena_alloc_count(cvn_allocator a);
int64_t           cvn_arena_traffic_since_reset(cvn_allocator a);
int64_t           cvn_stack_mark(cvn_allocator a);
void              cvn_stack_reset(cvn_allocator a, int64_t mark);
void              cvn_stack_destroy(cvn_allocator a);
/* trackingAllocator: РѕР±С‘СЂС‚РєР° РЅР°Рґ Р°Р»Р»РѕРєР°С‚РѕСЂРѕРј, СЃС‡РёС‚Р°СЋС‰Р°СЏ Р¶РёРІС‹Рµ Р±Р»РѕРєРё Рё Р±Р°Р№С‚С‹,
   СЃСѓРјРјР°СЂРЅС‹Р№ С‚СЂР°С„РёРє, РїРёРє Рё СЃР°Р№С‚С‹ Р°Р»Р»РѕРєР°С†РёР№ (РјРµС‚РєРё cvn_alloc_tagged). */
cvn_allocator     cvn_tracking_allocator(cvn_allocator backing, cvn_string label);
int64_t           cvn_tracking_live_blocks(cvn_allocator a);
int64_t           cvn_tracking_live_bytes(cvn_allocator a);
int64_t           cvn_tracking_total_bytes(cvn_allocator a);
int64_t           cvn_tracking_peak_bytes(cvn_allocator a);
const char       *cvn_tracking_label(cvn_allocator a);
/* РЎРІРѕРґРєР° РІ stderr: label, Р¶РёРІС‹Рµ/С‚СЂР°С„РёРє/РїРёРє, С‚РѕРї-N СЃР°Р№С‚РѕРІ РїРѕ Р±Р°Р№С‚Р°Рј. */
void              cvn_tracking_report(cvn_allocator a);

bool              cvn_debug_check(cvn_allocator a);
int64_t           cvn_debug_report(cvn_allocator a);
/* Р‘СЋРґР¶РµС‚ РїР°РјСЏС‚Рё debug-Р°Р»Р»РѕРєР°С‚РѕСЂР°: bytes > 0 вЂ” РјР°РєСЃРёРјСѓРј Р¶РёРІС‹С… Р±Р°Р№С‚,
   РїСЂРµРІС‹С€РµРЅРёРµ С„Р°С‚Р°Р»СЊРЅРѕ (exit 3 + cvn-report.json); bytes <= 0 СЃРЅРёРјР°РµС‚ Р»РёРјРёС‚. */
void              cvn_alloc_limit(cvn_allocator a, int64_t bytes);
void              cvn_debug_fail_on_leak(cvn_allocator a);
void              cvn_debug_destroy(cvn_allocator a);
void              cvn_debug_global_init(void);
void              cvn_allocator_destroy(cvn_allocator *a);

bool              cvn_is_aligned(void *p, int64_t align);
bool              cvn_is_null_ptr(void *p);
int64_t           cvn_ptr_addr(void *p);
void              cvn_mem_fill(void *p, uint8_t v, int64_t n);
void              cvn_mem_copy(void *dst, void *src, int64_t n);
uint8_t           cvn_mem_byte(void *p, int64_t i);
void              cvn_mem_set_byte(void *p, int64_t i, uint8_t v);

/* --- Fiber executor: Р·Р°РґР°С‡Рё, РїСѓР» РІРѕСЂРєРµСЂРѕРІ, event loop ------------------ */

typedef struct cvn_task cvn_task;
typedef void (*cvn_task_fn)(void *env);
typedef cvn_error (*cvn_main_fn)(void);

enum { CVN_IO_READ = 1, CVN_IO_WRITE = 2, CVN_IO_ERR = 4 };

/* РњРѕРґРµР»СЊ РїРѕС‚РѕРєРѕРІ РїСЂРѕРіСЂР°РјРјС‹ (С‡РёСЃР»Р° СЃРёРЅС…СЂРѕРЅРёР·РёСЂРѕРІР°РЅС‹ СЃ cvnc/threads.nim). */
typedef enum {
  CVN_THREADS_FIBER = 0,
  CVN_THREADS_TASKS = 1,
  CVN_THREADS_OS = 2,
  CVN_THREADS_OFF = 3
} cvn_threads_mode;

cvn_task *cvn_task_spawn(cvn_task_fn fn, const void *env,
                         int64_t env_size, int64_t result_size);
cvn_task *cvn_task_spawn_ex(cvn_task_fn fn, const void *env,
                            int64_t env_size, int64_t result_size,
                            int32_t no_lock);

/* Р’РёРґ Р±СѓС„РµСЂР° СЂРµР·СѓР»СЊС‚Р°С‚Р° Р·Р°РґР°С‡Рё: РЅСѓР¶РµРЅ, С‡С‚РѕР±С‹ panic РІРЅСѓС‚СЂРё Р·Р°РґР°С‡Рё РІРµСЂРЅСѓР»СЃСЏ
   С‡РµСЂРµР· await РєР°Рє error.Panic, Р° РЅРµ Р·Р°РІРµСЂС€РёР» РїСЂРѕС†РµСЃСЃ. Р—Р°РґР°С‡Рё, РїРѕСЂРѕР¶РґС‘РЅРЅС‹Рµ
   РєРѕРґРѕРіРµРЅРµСЂР°С‚РѕСЂРѕРј, РІСЃРµРіРґР° ERROR_KIND (!void) РёР»Рё TAGGED_KIND (cvn_result_*);
   OPAQUE_KIND вЂ” РєРѕСЂРЅРµРІР°СЏ Р·Р°РґР°С‡Р°, C-РєРѕРґ Рё РІСЃС‘, С‡С‚Рѕ РїРѕСЂРѕР¶РґРµРЅРѕ С‡РµСЂРµР·
   cvn_task_spawn/cvn_task_spawn_ex (С‚Р°Рј СЃРѕС…СЂР°РЅСЏРµС‚СЃСЏ РїСЂРµР¶РЅСЏСЏ СЃРµРјР°РЅС‚РёРєР°). */
enum {
  CVN_RESULT_ERROR_KIND = 0,  /* !void: cvn_error РїРѕ СЃРјРµС‰РµРЅРёСЋ 0 */
  CVN_RESULT_TAGGED_KIND = 1, /* cvn_result_*: tag=1, РѕС€РёР±РєР° РїРѕ СЃРјРµС‰РµРЅРёСЋ 8 */
  CVN_RESULT_OPAQUE_KIND = 2  /* СЂР°СЃРєР»Р°РґРєР° РЅРµРёР·РІРµСЃС‚РЅР° */
};

/* РЎРјРµС‰РµРЅРёРµ РїРѕР»СЏ err РІ СЃРіРµРЅРµСЂРёСЂРѕРІР°РЅРЅС‹С… cvn_result_*:
   {uint32_t tag; uint32_t _pad; union { T ok; cvn_error err; } u;}. */
#define CVN_RESULT_ERR_OFFSET 8

/* stackless: С‚РµР»Рѕ РґРѕРєР°Р·Р°РЅРѕ РЅРµ РїР°СЂРєСѓРµС‚СЃСЏ (С‡РёСЃС‚С‹Р№ РєР°Р»РёР±СЂ) вЂ” Р·Р°РґР°С‡Р° РёСЃРїРѕР»РЅСЏРµС‚СЃСЏ
   РїСЂСЏРјС‹Рј РІС‹Р·РѕРІРѕРј РЅР° СЃС‚РµРєРµ РІРѕСЂРєРµСЂР°, Р±РµР· С„РёР±СЂС‹. РЎС‚Р°РІРёС‚СЊ 1 РјРѕР¶РЅРѕ С‚РѕР»СЊРєРѕ РёР·
   РєРѕРґРѕРіРµРЅРµСЂР°С‚РѕСЂР°, РіРґРµ СЌС‚Рѕ СЃР»РµРґСѓРµС‚ РёР· Р°РЅР°Р»РёР·Р° СЌС„С„РµРєС‚РѕРІ.
   pool: РґРѕРјРµРЅ-РїСѓР» Р·Р°РґР°С‡Рё (СЌС‚Р°Рї 7). -1 вЂ” РЅР°СЃР»РµРґРѕРІР°С‚СЊ РїСѓР» РїРѕСЂРѕР¶РґР°СЋС‰РµР№ Р·Р°РґР°С‡Рё;
   РёРЅР°С‡Рµ id РѕР±СЉСЏРІР»РµРЅРЅРѕРіРѕ РїСѓР»Р° (0 вЂ” main). Р—Р°РґР°С‡Р° РёСЃРїРѕР»РЅСЏРµС‚СЃСЏ С‚РѕР»СЊРєРѕ РІРѕСЂРєРµСЂРѕРј
   СЃРІРѕРµРіРѕ РїСѓР»Р°, РЅР°СЂСѓС€РµРЅРёРµ вЂ” С„Р°С‚Р°Р»СЊРЅР°СЏ РѕС€РёР±РєР° СЂР°РЅС‚Р°Р№РјР°. */
cvn_task *cvn_task_spawn_typed(cvn_task_fn fn, const void *env,
                               int64_t env_size, int64_t result_size,
                               int32_t no_lock, int32_t result_kind,
                               int32_t stackless, int32_t detached,
                               int32_t pool);

/* РћСЃРІРѕР±РѕР¶РґРµРЅРёРµ С…РµРЅРґР»Р° Р·Р°РґР°С‡Рё. РҐРµРЅРґР» Р»РёРЅРµРµРЅ: РїРѕСЃР»Рµ РѕР±СЂР°Р±РѕС‚РєРё СЂРµР·СѓР»СЊС‚Р°С‚Р°
   `await` РµРіРѕ РЅСѓР¶РЅРѕ РѕСЃРІРѕР±РѕРґРёС‚СЊ СЂРѕРІРЅРѕ РѕРґРёРЅ СЂР°Р·. РћС‚СЃРѕРµРґРёРЅС‘РЅРЅС‹Рµ Р·Р°РґР°С‡Рё
   (`discard spawn`) РѕСЃРІРѕР±РѕР¶РґР°СЋС‚СЃСЏ СЂР°РЅС‚Р°Р№РјРѕРј СЃР°РјРё Рё release РЅРµ С‚СЂРµР±СѓСЋС‚.
   Р‘РµР· release Р·Р°РїРёСЃСЊ Р¶РёРІС‘С‚ РґРѕ Р·Р°РІРµСЂС€РµРЅРёСЏ РїСЂРѕС†РµСЃСЃР° (РЅРµ РїР°РґРµРЅРёРµ, РЅРѕ СѓС‚РµС‡РєР°). */
void      cvn_task_release(cvn_task *t);

/* РЎРєРѕР»СЊРєРѕ Р·Р°РїРёСЃРµР№ Р·Р°РґР°С‡ Р¶РёРІРѕ РїСЂСЏРјРѕ СЃРµР№С‡Р°СЃ (РІРєР»СЋС‡Р°СЏ РєРѕСЂРЅРµРІСѓСЋ). РџРѕСЃР»Рµ С‚РѕРіРѕ РєР°Рє
   РІСЃРµ С…РµРЅРґР»С‹ РѕС‚РїСѓС‰РµРЅС‹, РѕСЃС‚Р°С‘С‚СЃСЏ 1 вЂ” РєРѕСЂРЅРµРІР°СЏ Р·Р°РґР°С‡Р°. РџРѕР»РµР·РЅРѕ РґР»СЏ РїСЂРѕРІРµСЂРєРё
   РѕС‚СЃСѓС‚СЃС‚РІРёСЏ СѓС‚РµС‡РєРё. */
int64_t   cvn_task_live_count(void);
void      cvn_task_finish_current(const void *result, int64_t result_size);
void     *cvn_task_await(cvn_task *t);
void      cvn_sleep_ms(int64_t ms);
void      cvn_task_yield(void);

/* Fiber-aware СЃС‚СЂРѕРєРѕРІС‹Р№ РєР°РЅР°Р» (v0.12). */
cvn_result_ptr    cvn_channel_new(cvn_allocator a, int64_t capacity);
cvn_error         cvn_channel_send(void *state, cvn_string value);
cvn_result_string cvn_channel_recv(void *state);
void              cvn_channel_close(void *state);
void              cvn_channel_free(void *state);

/* Typed-array helpers РґР»СЏ seq[T]. */
cvn_result_ptr    cvn_seq_alloc(cvn_allocator a, int64_t bytes,
                                int64_t align);
cvn_result_ptr    cvn_seq_realloc(cvn_allocator a, void *p,
                                  int64_t old_bytes, int64_t new_bytes,
                                  int64_t align);
void              cvn_seq_free(cvn_allocator a, void *p, int64_t bytes);
void              cvn_seq_destroy_ptr(void *seqp, int64_t elemSize, void (*elemDestroy)(void *));
void              cvn_seq_destroy_ptr_objs(void *seqp, int64_t ptrSize, int64_t objSize, void (*objDestroy)(void *));
void             *cvn_null_ptr(void);
int       cvn_worker_id(void);
cvn_error cvn_error_make(int32_t code);
/* РћС€РёР±РєР° СЃ РїСЂРѕРёСЃС…РѕР¶РґРµРЅРёРµРј: origin вЂ” РёРЅРґРµРєСЃ РІ Р·Р°СЂРµРіРёСЃС‚СЂРёСЂРѕРІР°РЅРЅРѕР№ С‚Р°Р±Р»РёС†Рµ. */
cvn_error cvn_error_make_at(int32_t code, uint16_t origin);
/* POSIX: Р¶РґР°С‚СЊ РіРѕС‚РѕРІРЅРѕСЃС‚СЊ РґРµСЃРєСЂРёРїС‚РѕСЂР° (epoll). Windows: СЃРѕРєРµС‚С‹ СЂР°Р±РѕС‚Р°СЋС‚ С‡РµСЂРµР·
   IOCP, РїРѕСЌС‚РѕРјСѓ С„СѓРЅРєС†РёСЏ РѕСЃС‚Р°Р»Р°СЃСЊ legacy-СЃРѕРІРјРµСЃС‚РёРјРѕСЃС‚СЊСЋ вЂ” РѕРїСЂР°С€РёРІР°РµС‚
   РіРѕС‚РѕРІРЅРѕСЃС‚СЊ РєРѕРѕРїРµСЂР°С‚РёРІРЅРѕ, СѓСЃС‚СѓРїР°СЏ РІРѕСЂРєРµСЂ РјРµР¶РґСѓ РїСЂРѕРІРµСЂРєР°РјРё. */
int       cvn_task_wait_fd(int fd, uint32_t events);
void      cvn_task_notify_fd_close(int fd);
cvn_task *cvn_task_current(void);
void     *cvn_task_panic_top(void);
void      cvn_task_panic_set_top(void *frame);

cvn_error cvn_exec_run(cvn_main_fn fn, int workers, int stack_kb);
cvn_error cvn_exec_run_mode(cvn_threads_mode mode, cvn_main_fn fn,
                            int workers, int stack_kb);
/* Р’С‹Р±РѕСЂ РїРµСЂРµРєР»СЋС‡Р°С‚РµР»СЏ РєРѕРЅС‚РµРєСЃС‚Р° POSIX: 0 вЂ” ucontext (РїРѕ СѓРјРѕР»С‡Р°РЅРёСЋ),
   1 вЂ” СЂСѓРєРѕРїРёСЃРЅС‹Р№ asm x86-64. РќР° Windows Рё РЅРµ-x86-64 РёРіРЅРѕСЂРёСЂСѓРµС‚СЃСЏ. */
void cvn_exec_set_context_mode(int use_asm);

/* Р РµР¶РёРј В«РєСЂР°РґСѓС‰РёРµ Р»РµР№РЅС‹В»: РїСЂРё 1 serial-lane РїСѓР»Р° РјРѕР¶РµС‚ Р±СЂР°С‚СЊ РѕР±С‰СѓСЋ РѕС‡РµСЂРµРґСЊ Рё
   РєСЂР°СЃС‚СЊ РїР°СЂР°Р»Р»РµР»СЊРЅС‹Рµ Р·Р°РґР°С‡Рё, РѕСЃС‚Р°РІР°СЏСЃСЊ РµРґРёРЅСЃС‚РІРµРЅРЅС‹Рј РёСЃРїРѕР»РЅРёС‚РµР»РµРј impure-
   Р·Р°РґР°С‡ СЃРІРѕРµРіРѕ РґРѕРјРµРЅР°. РџРѕ СѓРјРѕР»С‡Р°РЅРёСЋ 0 (РїРѕРІРµРґРµРЅРёРµ tmFiber РЅРµ РјРµРЅСЏРµС‚СЃСЏ). */
void cvn_exec_set_stealing_lanes(int enabled);

/* Р§РёСЃР»Рѕ РїРѕС‚РѕРєРѕРІ event loop (СЃРµР№С‡Р°СЃ Windows: РЅРµСЃРєРѕР»СЊРєРѕ GQCS РЅР° РѕРґРЅРѕРј IOCP; 1..16). */
void cvn_exec_set_loop_workers(int count);

/* Р”РѕРјРµРЅС‹-РїСѓР»С‹ (СЌС‚Р°Рї 7). РўР°Р±Р»РёС†Р° РѕР±СЉСЏРІР»СЏРµС‚СЃСЏ РєРѕРґРѕРіРµРЅРµСЂР°С‚РѕСЂРѕРј: РїСѓР» 0 вЂ” main
   (size РёРіРЅРѕСЂРёСЂСѓРµС‚СЃСЏ, РµРјСѓ РґРѕСЃС‚Р°С‘С‚СЃСЏ РѕСЃС‚Р°С‚РѕРє РІРѕСЂРєРµСЂРѕРІ), РѕСЃС‚Р°Р»СЊРЅС‹Рµ РїРѕР»СѓС‡Р°СЋС‚
   size РІРѕСЂРєРµСЂРѕРІ РєР°Р¶РґС‹Р№ (0 С‚СЂР°РєС‚СѓРµС‚СЃСЏ РєР°Рє 1). РћР±С‰РµРµ С‡РёСЃР»Рѕ РІРѕСЂРєРµСЂРѕРІ вЂ”
   max(workers, 1 + СЃСѓРјРјР° СЂР°Р·РјРµСЂРѕРІ), РІРµСЂС…РЅСЏСЏ РіСЂР°РЅРёС†Р° CVN_MAX_WORKERS. */
typedef struct cvn_pool_spec {
  const char *name;
  int32_t size;
} cvn_pool_spec;

cvn_error cvn_exec_run_pools(cvn_threads_mode mode, cvn_main_fn fn, int workers,
                             int stack_kb, const cvn_pool_spec *pools,
                             int pool_count);

/* Р”РѕРјРµРЅ С‚РµРєСѓС‰РµР№ Р·Р°РґР°С‡Рё/РІРѕСЂРєРµСЂР°; -1 РІРЅРµ РёСЃРїРѕР»РЅРёС‚РµР»СЏ. */
int         cvn_pool_id(void);
int         cvn_pool_count(void);
int         cvn_pool_size(int id);        /* -1, РµСЃР»Рё РїСѓР»Р° РЅРµС‚ */
const char *cvn_pool_name(int id);        /* NULL, РµСЃР»Рё РїСѓР»Р° РЅРµС‚ */
/* РђРІС‚РѕР±Р°Р»Р°РЅСЃ РїРѕ СЃРµРјРµР№СЃС‚РІСѓ [base, base+count): РјРёРЅРёРјР°Р»СЊРЅС‹Р№ depth, РїСЂРё
   СЂР°РІРµРЅСЃС‚РІРµ вЂ” round-robin РєСѓСЂСЃРѕСЂ. РќРµРєРѕСЂСЂРµРєС‚РЅС‹Р№ РґРёР°РїР°Р·РѕРЅ вЂ” С„Р°С‚Р°Р»СЊРЅР°СЏ РѕС€РёР±РєР°. */
int         cvn_pool_pick(int base, int count);
/* Р–С‘СЃС‚РєРёР№ РёРЅРґРµРєСЃ РІ СЃРµРјРµР№СЃС‚РІРµ: base + idx; РІС‹С…РѕРґ Р·Р° РіСЂР°РЅРёС†С‹ вЂ” С„Р°С‚Р°Р»СЊРЅР°СЏ РѕС€РёР±РєР°. */
int         cvn_pool_at(int base, int idx);
/* РќР°Р±Р»СЋРґР°РµРјРѕСЃС‚СЊ РґРѕРјРµРЅР°: Р°С‚РѕРјР°СЂРЅС‹Р№ depth РїСѓР»Р° (-1, РµСЃР»Рё РїСѓР»Р° РЅРµС‚) Рё СЃСѓРјРјР°
   РїРѕ РІСЃРµРј РїСѓР»Р°Рј; РґР»СЏ cvn-stats Рё РѕС‚Р»Р°РґРєРё. */
int         cvn_pool_depth(int id);
long long   cvn_pool_depth_total(void);
/* Р”РёРЅР°РјРёС‡РµСЃРєРѕРµ СЃРµРјРµР№СЃС‚РІРѕ РґРѕРјРµРЅРѕРІ: РјР°С‚РµСЂРёР°Р»РёР·СѓРµС‚СЃСЏ РІ main РґРѕ РїРµСЂРІС‹С… spawn;
   Р·Р°Р±РёСЂР°РµС‚ count РІРѕСЂРєРµСЂРѕРІ РёР· С…РІРѕСЃС‚Р° main. */
void        cvn_pool_configure(int base, int count, const char *name);
int         cvn_pool_family_count(int base);

/* В«РўРѕС‡РєР° РІ РєРѕРґРµВ» РґР»СЏ watchdog (debug): РґРµС€С‘РІС‹Р№ store СЃС‚Р°С‚РёС‡РµСЃРєРѕР№ СЃС‚СЂРѕРєРё.
   Р’ release РєРѕРґРѕРіРµРЅРµСЂР°С‚РѕСЂ РјРµС‚РєРё РЅРµ emit-РёС‚, РІС‹Р·РѕРІ СЃС‚Р°РЅРѕРІРёС‚СЃСЏ no-op. */
void        cvn_task_mark(const char *where);
/* РџР°РЅРёРєР°: Р·Р°РїРѕРјРЅРёС‚СЊ РїРѕСЃР»РµРґРЅСЋСЋ РјРµС‚РєСѓ (РІС‹Р·С‹РІР°РµС‚ cvn_task_mark) Рё РїРѕРґРєР»СЋС‡РёС‚СЊ
   РїСЂРѕРІР°Р№РґРµСЂР° РєРѕРЅС‚РµРєСЃС‚Р° С„РёР±СЂС‹ (СЂРµРіРёСЃС‚СЂРёСЂСѓРµС‚ РёСЃРїРѕР»РЅРёС‚РµР»СЊ, РµСЃР»Рё СЃР»РёРЅРєРѕРІР°РЅ).
   РўР°Рє cvnrt_panic.c РЅРµ Р·Р°РІРёСЃРёС‚ РѕС‚ cvnrt_fiber.c РІ release-СЃР±РѕСЂРєР°С…. */
void        cvn_panic_note_mark(const char *where);
/* РљРѕРЅС‚РµРєСЃС‚ С„РёР±СЂС‹ РґР»СЏ РїР°РЅРёРєРё Рё cvn-report.json: РїСѓР», РІРѕСЂРєРµСЂ, РїРѕСЃР»РµРґРЅСЏСЏ РјРµС‚РєР°.
   РџСЂРѕРІР°Р№РґРµСЂ СЂРµРіРёСЃС‚СЂРёСЂСѓРµС‚ РёСЃРїРѕР»РЅРёС‚РµР»СЊ С„РёР±СЂ, РµСЃР»Рё РѕРЅ СЃР»РёРЅРєРѕРІР°РЅ. */
typedef struct cvn_panic_info_s {
  const char *pool;   /* РёРјСЏ РїСѓР»Р°; NULL РІРЅРµ РёСЃРїРѕР»РЅРёС‚РµР»СЏ */
  int worker;         /* РЅРѕРјРµСЂ РІРѕСЂРєРµСЂР°; -1 РІРЅРµ РёСЃРїРѕР»РЅРёС‚РµР»СЏ */
  const char *mark;   /* РїРѕСЃР»РµРґРЅСЏСЏ РјРµС‚РєР° cvn_task_mark; NULL РёР»Рё "" */
} cvn_panic_info;
typedef void (*cvn_panic_info_fn)(cvn_panic_info *out);
void        cvn_panic_set_info_fn(cvn_panic_info_fn fn);
/* Р—Р°РїРѕР»РЅРёС‚СЊ РєРѕРЅС‚РµРєСЃС‚ С‚РµРєСѓС‰РµРіРѕ РїРѕС‚РѕРєР°: mark РІСЃРµРіРґР°, pool/worker вЂ” РµСЃР»Рё
   РёСЃРїРѕР»РЅРёС‚РµР»СЊ СЃР»РёРЅРєРѕРІР°РЅ Рё Р·Р°СЂРµРіРёСЃС‚СЂРёСЂРѕРІР°Р» РїСЂРѕРІР°Р№РґРµСЂР°. */
void        cvn_panic_get_info(cvn_panic_info *out);

/* --- РўСЂР°СЃСЃРёСЂРѕРІРєР° СЃРѕР±С‹С‚РёР№ (CVN_TRACE=1) ------------------------------------
 * РљРѕР»СЊС†Рѕ С„РёРєСЃРёСЂРѕРІР°РЅРЅРѕРіРѕ СЂР°Р·РјРµСЂР° (128 Р·Р°РїРёСЃРµР№, РІ РѕС‚С‡С‘С‚ РїРѕРїР°РґР°СЋС‚ РїРѕСЃР»РµРґРЅРёРµ
 * 100): spawn, park/unpark, fd_wait, РѕС‚РїСЂР°РІРєР°/РїСЂРёС‘Рј РєР°РЅР°Р»Р° Рё РєСЂСѓРїРЅС‹Рµ
 * Р°Р»Р»РѕРєР°С†РёРё debug-Р°Р»Р»РѕРєР°С‚РѕСЂР° (>= 64 РљРёР‘). Р’РєР»СЋС‡РµРЅРёРµ С‡РёС‚Р°РµС‚СЃСЏ РёР· CVN_TRACE
 * РѕРґРёРЅ СЂР°Р· РїСЂРё РїРµСЂРІРѕРј РѕР±СЂР°С‰РµРЅРёРё (РЅРµ "0"/"false"/"off"); РїРѕРєР° РІС‹РєР»СЋС‡РµРЅРѕ,
 * cvn_trace_event СЃСЂР°Р·Сѓ РІРѕР·РІСЂР°С‰Р°РµС‚СЃСЏ. РџР°РјСЏС‚СЊ РЅРµ РІС‹РґРµР»СЏРµС‚СЃСЏ; Р·Р°РїРёСЃСЊ С…РІРѕСЃС‚Р°
 * trace[] РІ cvn-report.json вЂ” РїРѕСЃР»РµРґРЅРёРµ 100 СЃРѕР±С‹С‚РёР№ СЃ РІСЂРµРјРµРЅРµРј РІ РјРєСЃ РѕС‚
 * РїРµСЂРІРѕРіРѕ РѕР±СЂР°С‰РµРЅРёСЏ. РџСЂРµРґРЅР°Р·РЅР°С‡РµРЅРѕ, С‡С‚РѕР±С‹ Р°РіРµРЅС‚ РІРёРґРµР», С‡С‚Рѕ РїСЂРѕРёСЃС…РѕРґРёР»Рѕ РїРµСЂРµРґ
 * Р·Р°РІРёСЃР°РЅРёРµРј, Р±РµР· РІРЅРµС€РЅРµР№ С‚СЂР°СЃСЃРёСЂРѕРІРєРё. */
int         cvn_trace_enabled(void);
void        cvn_trace_event(const char *kind, const char *detail);

/* --- РћРЅР»Р°Р№РЅ-РЅР°Р±Р»СЋРґРµРЅРёРµ (CVN_SNAPSHOT_ENABLE=1) -----------------------------
 * РќРёС‚СЊ-РЅР°Р±Р»СЋРґР°С‚РµР»СЊ С‡РёС‚Р°РµС‚ cvnctl.json РёР· CVN_REPORT_DIR, РїРёС€РµС‚ PID РІ
 * cvn-pid.txt Рё СЃРЅРёРјР°РµС‚ cvn-mem-1/cvn-prof-1 Р±РµР· РѕСЃС‚Р°РЅРѕРІРєРё РїСЂРѕРіСЂР°РјРјС‹.
 * cvn_diag_* вЂ” РїСЂРѕРіСЂР°РјРјРЅС‹Р№ API РјРѕРґСѓР»СЏ core/diag. */
typedef struct cvn_mem_totals {
  unsigned long long liveBlocks;
  unsigned long long liveBytes;
  unsigned long long peakBytes;
  unsigned long long totalBytes;
} cvn_mem_totals;

typedef void (*cvn_live_block_fn)(void *ctx, const void *addr,
                                  unsigned long long size,
                                  const char *tag, const char *where);

/* РћР±С…РѕРґ Р¶РёРІС‹С… Р±Р»РѕРєРѕРІ debug-Р°Р»Р»РѕРєР°С‚РѕСЂР° РїРѕРґ РµРіРѕ Р±Р»РѕРєРёСЂРѕРІРєРѕР№. Р’РѕР·РІСЂР°С‰Р°РµС‚ С‡РёСЃР»Рѕ
   РїРµСЂРµРґР°РЅРЅС‹С… Р±Р»РѕРєРѕРІ; totals РјРѕР¶РµС‚ Р±С‹С‚СЊ NULL. */
int cvn_dbg_live_visit(cvn_live_block_fn fn, void *ctx,
                       cvn_mem_totals *totals);
/* id С‚РµРєСѓС‰РµРіРѕ С„РёР±РµСЂР° (РїРѕ TLS РёСЃРїРѕР»РЅРёС‚РµР»СЏ; -1 вЂ” РЅРµ РІ С„РёР±РµСЂ-Р·Р°РґР°С‡Рµ РёР»Рё
   РёСЃРїРѕР»РЅРёС‚РµР»СЊ РЅРµ СЃР»РёРЅРєРѕРІР°РЅ). РЎР»Р°Р±РѕРµ РѕР±СЂР°С‰РµРЅРёРµ: Р±РµР· cvnrt_fiber.c вЂ” -1. */
int cvn_fiber_current_id(void);
/* Р Р°Р·Р±РёРІРєР° Р¶РёРІС‹С… Р±Р»РѕРєРѕРІ debug-Р°Р»Р»РѕРєР°С‚РѕСЂР° РїРѕ id С„РёР±РµСЂР° (-1 вЂ” РІРЅРµ Р·Р°РґР°С‡Рё). */
int cvn_dbg_live_by_fiber(int *out_fiber, unsigned long long *out_blocks,
                          unsigned long long *out_bytes, int max);
/* РђРіСЂРµРіР°С‚С‹ Р°Р»Р»РѕРєР°С†РёР№ РїРѕ С†РµРїРѕС‡РєРµ РєР°РґСЂРѕРІ (CVN_ALLOC_STACKS=1): РІС‹Р·С‹РІР°РµС‚ fn
   РґР»СЏ РєР°Р¶РґРѕРіРѕ СЃР°Р№С‚Р°; frames вЂ” Р°РґСЂРµСЃР° РєР°РґСЂРѕРІ (n <= 8). */
typedef void (*cvn_alloc_site_fn)(void *ctx, void *const *frames, int n,
                                  unsigned long long calls,
                                  unsigned long long bytes);
int cvn_dbg_alloc_sites(cvn_alloc_site_fn fn, void *ctx);

/* РРЅРёС†РёР°Р»РёР·Р°С†РёСЏ РєРѕРЅС‚СѓСЂР° РЅР°Р±Р»СЋРґРµРЅРёСЏ (РІС‹Р·С‹РІР°РµС‚СЃСЏ РёР· cvn_rt_init РІСЃРµРіРґР°;
   Р±РµР· CVN_SNAPSHOT_ENABLE=1 РЅРµ СЃРѕР·РґР°С‘С‚ РЅРёС‚СЊ Рё РЅРёС‡РµРіРѕ РЅРµ РїРёС€РµС‚). */
void cvn_rt_observe_init(void);
/* Р РµРіРёСЃС‚СЂРёСЂСѓРµС‚ atexit-СЃРЅРёРјРѕРє cvn-mem-1.exit.json (CVN_SNAPSHOT_ENABLE=1);
   РІС‹Р·С‹РІР°РµС‚СЃСЏ РґРѕ РёРЅРёС†РёР°Р»РёР·Р°С†РёРё debug-Р°Р»Р»РѕРєР°С‚РѕСЂР°, С‡С‚РѕР±С‹ СЃРЅРёРјРѕРє РїРёСЃР°Р»СЃСЏ РїРѕСЃР»Рµ
   РѕС‚С‡С‘С‚Р° РѕР± СѓС‚РµС‡РєР°С…. */
void cvn_rt_observe_atexit_init(void);
/* РЎРµРјРїР»РёСЂСѓСЋС‰РёР№ РїСЂРѕС„Р°Р№Р»РµСЂ (CVN_SAMPLE=1, CVN_SAMPLE_MS=10): cvn-sample-1. */
void cvn_sample_init(void);
int  cvn_sample_enabled(void);
int  cvn_sample_period_ms(void);
void cvn_sample_tick(void);
/* РџРµСЂРёРѕРґРёС‡РµСЃРєРёР№ СЃРµРјРїР» РёР· РіРѕСЂСЏС‡РµРіРѕ РїСѓС‚Рё РІРѕСЂРєРµСЂР°: РЅРµ С‡Р°С‰Рµ СЂР°Р·Р° РІ CVN_SAMPLE_MS
   РЅР° РІРѕСЂРєРµСЂР° (РїСЂРѕРІРµСЂРєР° РїРµСЂРёРѕРґР° вЂ” РєР°Р¶РґР°СЏ 64-СЏ Р·Р°РґР°С‡Р°); mark вЂ” РјРµС‚РєР° Р·Р°РґР°С‡Рё. */
void cvn_sample_worker_tick(int worker_id, const char *mark);
int  cvn_sample_dump(const char *label);
typedef int (*cvn_sample_worker_provider_fn)(char *folded, size_t cap,
                                             char *self_name, size_t self_cap);
void cvn_sample_set_worker_provider(cvn_sample_worker_provider_fn fn);
void cvn_sample_note(const char *folded, const char *self_name);
void cvn_sample_add_self(const char *self_name);
/* РџСЂРѕРіСЂР°РјРјРЅС‹Р№ API core/diag. */
void cvn_diag_phase_mark(const char *name);
void cvn_diag_snapshot_mem(const char *label);
void cvn_diag_snapshot_prof(const char *label);

/* Р‘Р°СЂСЊРµСЂ stop-the-world РґР»СЏ РєРѕРЅСЃРёСЃС‚РµРЅС‚РЅРѕРіРѕ СЃРЅРёРјРєР° РїР°РјСЏС‚Рё (cvn-mem-1).
   cvn_rt_barrier_begin РїСЂРѕСЃРёС‚ РІРѕСЂРєРµСЂРѕРІ РёСЃРїРѕР»РЅРёС‚РµР»СЏ РІСЃС‚Р°С‚СЊ РЅР° С‚РѕС‡РєР°С…
   Р±РµР·РѕРїР°СЃРЅРѕСЃС‚Рё (РІРµСЂС… worker_loop, РјРµР¶РґСѓ Р·Р°РґР°С‡Р°РјРё) Рё Р¶РґС‘С‚ РЅРµ РґРѕР»СЊС€Рµ
   timeout_ms (<=0 вЂ” 50 РјСЃ). Р’РѕР·РІСЂР°С‰Р°РµС‚ 1, РµСЃР»Рё РІСЃРµ РІРѕСЂРєРµСЂС‹ РѕСЃС‚Р°РЅРѕРІР»РµРЅС‹ (РёР»Рё
   РёСЃРїРѕР»РЅРёС‚РµР»СЏ РЅРµС‚ Рё РЅРµС‚ РїРѕР»СЊР·РѕРІР°С‚РµР»СЊСЃРєРёС… OS-РїРѕС‚РѕРєРѕРІ), Рё 0 РїСЂРё С‚Р°Р№РјР°СѓС‚Рµ РёР»Рё
   Р¶РёРІС‹С… OS-РїРѕС‚РѕРєР°С… РјРёРјРѕ РёСЃРїРѕР»РЅРёС‚РµР»СЏ вЂ” С‚РѕРіРґР° СЃРЅРёРјРѕРє РїРёС€РµС‚СЃСЏ СЃ
   consistent=false. cvn_rt_barrier_end СЃРЅРёРјР°РµС‚ Р·Р°РїСЂРѕСЃ Рё Р±СѓРґРёС‚ РІРѕСЂРєРµСЂРѕРІ;
   cvn_rt_barrier_last_pause_us вЂ” РґР»РёС‚РµР»СЊРЅРѕСЃС‚СЊ РїРѕСЃР»РµРґРЅРµР№ РїР°СѓР·С‹ РІ РјРєСЃ. */
int  cvn_rt_barrier_begin(int timeout_ms);
void cvn_rt_barrier_end(void);
int  cvn_rt_barrier_last_pause_us(void);
int  cvn_rt_barrier_elapsed_us(void);
/* Р§РёСЃР»Рѕ Р¶РёРІС‹С… РїРѕР»СЊР·РѕРІР°С‚РµР»СЊСЃРєРёС… OS-РїРѕС‚РѕРєРѕРІ (cvn_thread_start), РЅРµ СЃС‡РёС‚Р°СЏ
   РїРѕС‚РѕРєРѕРІ СЃР°РјРѕРіРѕ СЂР°РЅС‚Р°Р№РјР° (РЅРёС‚СЊ-РЅР°Р±Р»СЋРґР°С‚РµР»СЊ, СЃРѕР±С‹С‚РёР№РЅС‹Р№ С†РёРєР», РІРѕСЂРєРµСЂС‹). */
int  cvn_rt_os_threads_live(void);

/* --- РџСЂРѕС†РµРґСѓСЂРЅС‹Рµ С‚Р°Р№РјРµСЂС‹ (CVN_PROF=1, С‚РѕР»СЊРєРѕ debug) -----------------------
 * РљРѕРґРѕРіРµРЅРµСЂР°С‚РѕСЂ РІ debug РѕР±РѕСЂР°С‡РёРІР°РµС‚ РєР°Р¶РґСѓСЋ РґРѕСЃС‚РёР¶РёРјСѓСЋ РїСЂРѕС†РµРґСѓСЂСѓ РІС‹Р·РѕРІР°РјРё
 * cvn_prof_enter(id) / cvn_prof_exit(id), РіРґРµ id вЂ” РЅРѕРјРµСЂ РїСЂРѕС†РµРґСѓСЂС‹ РІРѕ
 * РІСЃС‚СЂРѕРµРЅРЅРѕР№ РєР°СЂС‚Рµ cvn_map_procs (cvn_rt_map_proc). РџРѕ СѓРјРѕР»С‡Р°РЅРёСЋ С‚Р°Р№РјРµСЂС‹
 * РІС‹РєР»СЋС‡РµРЅС‹: enter/exit СЃСЂР°Р·Сѓ РІРѕР·РІСЂР°С‰Р°СЋС‚СЃСЏ. РџСЂРё CVN_PROF=1 (РЅРµ "0"/"false"/
 * "off") РЅР°РєР°РїР»РёРІР°СЋС‚СЃСЏ С‡РёСЃР»Рѕ РІС‹Р·РѕРІРѕРІ Рё РІСЂРµРјСЏ (РјРєСЃ, QPC РЅР° Windows,
 * CLOCK_MONOTONIC РЅР° POSIX): inclusive (РІСЃСЏ РїСЂРѕС†РµРґСѓСЂР°) Рё exclusive (Р±РµР·
 * РґРѕС‡РµСЂРЅРёС… РІС‹Р·РѕРІРѕРІ). РџР°РјСЏС‚СЊ РЅРµ РІС‹РґРµР»СЏРµС‚СЃСЏ: С‚Р°Р±Р»РёС†Р° С„РёРєСЃРёСЂРѕРІР°РЅРЅРѕРіРѕ СЂР°Р·РјРµСЂР°
 * CVN_PROF_TABLE_SIZE Рё С‚РµРЅРµРІРѕР№ СЃС‚РµРє РєР°РґСЂРѕРІ CVN_PROF_STACK_DEPTH РЅР° РїРѕС‚РѕРє;
 * СЃРІРµСЂС… С‚Р°Р±Р»РёС†С‹ вЂ” СЃС‡С‘С‚РЅС‹Р№ СЂРµР¶РёРј (overflow.calls/inclusive/exclusive Рё
 * stackOverflow/unmatchedExits), Р±РµР· РёРјС‘РЅ. CVN_PROF_MAX=N (1..4096) СЃСѓР¶Р°РµС‚
 * Р°РєС‚РёРІРЅСѓСЋ С‡Р°СЃС‚СЊ С‚Р°Р±Р»РёС†С‹ вЂ” РґР»СЏ РїСЂРѕРІРµСЂРєРё СЂРµР¶РёРјР° РїРµСЂРµРїРѕР»РЅРµРЅРёСЏ.
 * РџСЂРё РІС‹С…РѕРґРµ РїСЂРѕС†РµСЃСЃР° РїРёС€РµС‚СЃСЏ cvn-prof.json (СЃС…РµРјР° cvn-prof-1) РІ
 * CVN_REPORT_DIR (РїРѕ СѓРјРѕР»С‡Р°РЅРёСЋ build/): procs[], top[] (С‚РѕРї-N РїРѕ exclusive),
 * modules[] (РїРѕ С„Р°Р№Р»Р°Рј .conv), pools[] (РїРѕ РїСѓР»Р°Рј РёСЃРїРѕР»РЅРёС‚РµР»СЏ). Р­С‚Рѕ coarse-
 * РёРЅСЃС‚СЂСѓРјРµРЅС‚Р°С†РёСЏ РґР»СЏ Р°РіРµРЅС‚Р°, Р° РЅРµ Р·Р°РјРµРЅР° СЃРµРјРїР»РёСЂРѕРІР°РЅРёСЋ. */
#define CVN_PROF_TABLE_SIZE 4096
#define CVN_PROF_STACK_DEPTH 256
void        cvn_prof_enter(int id);
void        cvn_prof_exit(int id);
/* РџРѕР»СЊР·РѕРІР°С‚РµР»СЊСЃРєРёРµ СЂРµРіРёРѕРЅС‹ РІСЂРµРјРµРЅРё (core/diag regionBegin/regionEnd):
   СЂР°Р±РѕС‚Р°СЋС‚ РІ debug Рё release РїСЂРё CVN_PROF=1, РїРѕРїР°РґР°СЋС‚ РІ regions[] РїСЂРѕС„РёР»СЏ. */
void        cvn_prof_region_begin(const char *label);
void        cvn_prof_region_end(void);
/* Live-РґР°РјРї С‚Р°Р±Р»РёС†С‹ С‚Р°Р№РјРµСЂРѕРІ РІ cvn-prof-1.<label>.json (РїСѓСЃС‚Р°СЏ РјРµС‚РєР° вЂ”
   cvn-prof-1.json) СЃ РїРѕР»СЏРјРё ts/since; reset РѕР±РЅСѓР»СЏРµС‚ СЃС‡С‘С‚С‡РёРєРё РїРѕСЃР»Рµ РґР°РјРїР°.
   Р’РѕР·РІСЂР°С‰Р°РµС‚ 0 РїСЂРё СѓСЃРїРµС…Рµ, -1 РµСЃР»Рё С‚Р°Р№РјРµСЂС‹ РІС‹РєР»СЋС‡РµРЅС‹/РѕС€РёР±РєР° Р·Р°РїРёСЃРё. */
int         cvn_prof_dump(const char *label, int reset);

/* --- OS threads: Р±РµР· РёСЃРїРѕР»РЅРёС‚РµР»СЏ, С‚РѕР»СЊРєРѕ РћРЎ-РїСЂРёРјРёС‚РёРІС‹ -----------------
 * Р РµР¶РёРј {.threads: threads.}: РїРѕС‚РѕРє СЃРѕР·РґР°С‘С‚СЃСЏ РћРЎ, РїР»Р°РЅРёСЂРѕРІС‰РёРєР° Рё РїР°СЂРєРѕРІРєРё РЅРµС‚.
 * РљРѕРЅС‚СЂР°РєС‚С‹ (РїРѕРґСЂРѕР±РЅРѕ вЂ” docs/THREADS.md):
 *   - С‚РµР»Рѕ РїРѕС‚РѕРєР° вЂ” proc(ctx: pointer): !void; СЂРµР·СѓР»СЊС‚Р°С‚С‹ вЂ” С‡РµСЂРµР· СЂР°Р·РґРµР»СЏРµРјСѓСЋ
 *     РїР°РјСЏС‚СЊ, РѕС€РёР±РєР° С‚РµР»Р° (РІРєР»СЋС‡Р°СЏ Panic) РІРѕР·РІСЂР°С‰Р°РµС‚СЃСЏ РёР· join;
 *   - С…РµРЅРґР» Р»РёРЅРµРµРЅ: СЂРѕРІРЅРѕ РѕРґРёРЅ join, Р»РёР±Рѕ detach; РїРѕРІС‚РѕСЂРЅС‹Р№/РїРµСЂРµРєСЂС‘СЃС‚РЅС‹Р№
 *     РІС‹Р·РѕРІ вЂ” UB. Р”РµСЃС‚СЂСѓРєС‚РѕСЂР° Сѓ С…РµРЅРґР»Р° РЅРµС‚: Р·Р°РїРёСЃСЊ РѕСЃРІРѕР±РѕР¶РґР°РµС‚ СЂР°РЅС‚Р°Р№Рј;
 *   - Р°Р»Р»РѕРєР°С‚РѕСЂ С…РµРЅРґР»Р° РѕР±СЏР·Р°РЅ РїРµСЂРµР¶РёС‚СЊ РїРѕС‚РѕРє (Р·Р°РїРёСЃСЊ РѕСЃРІРѕР±РѕР¶РґР°РµС‚СЃСЏ РёР· С‚РѕРіРѕ
 *     РїРѕС‚РѕРєР°, РєРѕС‚РѕСЂС‹Р№ РѕС‚РїСѓСЃС‚РёР» РїРѕСЃР»РµРґРЅСЋСЋ СЃСЃС‹Р»РєСѓ);
 *   - join РїРѕСЃР»Рµ Panic РѕСЃС‚Р°РІР»СЏРµС‚ С‚РµРєСЃС‚ РїР°РЅРёРєРё РІ TLS РґР¶РѕР№РЅРµСЂР° (panicMessage());
 *   - РїР°РЅРёРєР° РІ РѕС‚СЃРѕРµРґРёРЅС‘РЅРЅРѕРј РїРѕС‚РѕРєРµ РїРµС‡Р°С‚Р°РµС‚СЃСЏ РІ stderr Рё РЅРµ СѓР±РёРІР°РµС‚ РїСЂРѕС†РµСЃСЃ.
 * Р’ threads-СЃР±РѕСЂРєРµ (-DCVN_THREADS_RUNTIME=1) fiber-РµРґРёРЅРёС†С‹ РЅРµ Р»РёРЅРєСѓСЋС‚СЃСЏ. */

typedef cvn_error (*cvn_thread_fn)(void *ctx);

cvn_result_ptr cvn_thread_start(cvn_allocator a, cvn_thread_fn fn,
                                void *ctx, int64_t stack_bytes);
cvn_error      cvn_thread_join(void *t);      /* РѕСЃРІРѕР±РѕР¶РґР°РµС‚ Р·Р°РїРёСЃСЊ */
void           cvn_thread_detach(void *t);    /* РѕСЃРІРѕР±РѕРґРёС‚ СЃР°РјР° */
int64_t        cvn_thread_self_id(void);
void           cvn_thread_sleep_ms(int64_t ms);

cvn_result_ptr cvn_mutex_new(cvn_allocator a);
void           cvn_mutex_free(void *m);
cvn_error      cvn_mutex_lock(void *m);
cvn_error      cvn_mutex_unlock(void *m);
bool           cvn_mutex_trylock(void *m);

cvn_result_ptr cvn_cond_new(cvn_allocator a);
void           cvn_cond_free(void *c);
cvn_error      cvn_cond_wait(void *c, void *m);
cvn_error      cvn_cond_timedwait(void *c, void *m, int64_t ms); /* Timeout */
void           cvn_cond_signal(void *c);
void           cvn_cond_broadcast(void *c);

cvn_result_ptr cvn_once_new(cvn_allocator a);
void           cvn_once_free(void *o);
cvn_error      cvn_once_call(void *o, cvn_thread_fn fn, void *ctx);

cvn_result_ptr cvn_sem_new(cvn_allocator a, int64_t initial);
void           cvn_sem_free(void *s);
cvn_error      cvn_sem_wait(void *s);
cvn_error      cvn_sem_timedwait(void *s, int64_t ms); /* Timeout */
bool           cvn_sem_trywait(void *s);
void           cvn_sem_post(void *s);
int64_t        cvn_sem_count(void *s);

cvn_result_string cvn_str_concat(cvn_allocator a, cvn_string x, cvn_string y);
cvn_result_string cvn_str_from_cstr(cvn_allocator a, const char *p);
cvn_result_string cvn_str_from_bytes_len(cvn_allocator a, const char *p,
                                         int64_t n);
cvn_result_string cvn_str_from_byteptr(cvn_allocator a, const uint8_t *p,
                                       int64_t n);
void *            cvn_str_cstr(cvn_string s);
void *            cvn_null_pointer(void);
void              cvn_str_destroy(cvn_string *s);
bool              cvn_str_equal(cvn_string x, cvn_string y);
int64_t           cvn_hash_i64(int64_t v);
int64_t           cvn_hash_ptr(void *p);
int64_t           cvn_hash_string(cvn_string s);
cvn_error         cvn_io_println(cvn_string s);
cvn_error         cvn_io_eprintln(cvn_string s);
cvn_error         cvn_io_print_parts(const cvn_print_part *parts, int64_t n);

/* UTF-8: РґРµРєРѕРґРёСЂРѕРІР°РЅРёРµ, РїСЂРѕРІРµСЂРєР°, РѕР±СЂР°С‚РЅРѕРµ РєРѕРґРёСЂРѕРІР°РЅРёРµ. */
bool              cvn_utf8_validate(cvn_string s);
cvn_result_u32    cvn_str_rune_at(cvn_string s, int64_t byte_idx);
cvn_result_i64    cvn_str_rune_offset(cvn_string s, int64_t rune_idx);
int64_t           cvn_str_rune_len(cvn_string s);
cvn_result_u32    cvn_rune_checked(int64_t x);
cvn_result_string cvn_str_from_rune(cvn_allocator a, uint32_t r);

/* UTF-16: РєРѕРЅРІРµСЂСЃРёРё, РїСЂРѕРІРµСЂРєР°, РґР»РёРЅР° РІ code points. */
cvn_result_wstring cvn_wstr_from_utf8(cvn_allocator a, cvn_string s);
cvn_result_string  cvn_wstr_to_utf8(cvn_allocator a, cvn_wstring s);
void               cvn_wstr_destroy(cvn_wstring *s);
bool               cvn_wstr_equal(cvn_wstring x, cvn_wstring y);
int64_t            cvn_wstr_hash(cvn_wstring s);
bool               cvn_wstr_validate(cvn_wstring s);
int64_t            cvn_wstr_code_points(cvn_wstring s);
cvn_string        cvn_http_date(void);
cvn_result_i64    cvn_error_i64(int32_t code);

void              cvn_rt_init(void);
void              cvn_rt_report_error(cvn_error e);
/* РћС€РёР±РєР° РІРЅСѓС‚СЂРё defer/errdefer: СЂРµРїРѕСЂС‚РёС‚СЃСЏ РѕС‚РґРµР»СЊРЅС‹Рј РєР°РЅР°Р»РѕРј (stderr) Рё РЅРµ
   РїРѕРґРјРµРЅСЏРµС‚ РёСЃС…РѕРґРЅСѓСЋ РѕС€РёР±РєСѓ. original.code == 0 вЂ” СѓСЃРїРµС€РЅС‹Р№ РІС‹С…РѕРґ С„СѓРЅРєС†РёРё. */
void              cvn_cleanup_failed(cvn_error original, cvn_error cleanup);
void              cvn_rt_assert_fail(const char *where, const char *msg);
void              cvn_panic(cvn_string msg);
const char       *cvn_error_message(int32_t code);
/* Р РµРіРёСЃС‚СЂР°С†РёСЏ С‚Р°Р±Р»РёС†С‹ РїСЂРѕРёСЃС…РѕР¶РґРµРЅРёСЏ (РіРµРЅРµСЂРёСЂСѓРµС‚СЃСЏ РєРѕРјРїРёР»СЏС‚РѕСЂРѕРј). */
void              cvn_rt_set_diag_table(const cvn_errdiag *table, int count);
/* "file:line" СЃР°Р№С‚Р° fail РёР»Рё NULL, РµСЃР»Рё РїСЂРѕРёСЃС…РѕР¶РґРµРЅРёСЏ РЅРµС‚. */
const char       *cvn_error_origin_text(cvn_error e);
/* РЎРѕРѕР±С‰РµРЅРёРµ СЃР°Р№С‚Р° fail Р»РёР±Рѕ СЃС‚Р°РЅРґР°СЂС‚РЅРѕРµ СЃРѕРѕР±С‰РµРЅРёРµ РїРѕ РєРѕРґСѓ (РЅРµ NULL). */
const char       *cvn_error_text(cvn_error e);
/* РџСѓС‚СЊ РѕС€РёР±РєРё (РїРѕР»Рµ errorPath РІ cvn-report.json): РєРѕР»СЊС†Рѕ РїРѕСЃР»РµРґРЅРёС… СЃР°Р№С‚РѕРІ
   РѕС€РёР±РєРё РІ TLS РїРѕС‚РѕРєР°. Р—Р°РїРѕР»РЅСЏРµС‚СЃСЏ РєРѕРґРѕРіРµРЅРµСЂР°С†РёРµР№ РїСЂРё --error-path (debug):
   push РЅР° fail Рё РЅРµСЏРІРЅРѕРј propagate, reset РїСЂРё РІС…РѕРґРµ РІ catch. */
void              cvn_err_path_push(const char *site);
void              cvn_err_path_reset(void);
int               cvn_err_path_count(void);
const char       *cvn_err_path_at(int idx);

#ifdef __cplusplus
}
#endif

#endif /* CVNRT_H */
