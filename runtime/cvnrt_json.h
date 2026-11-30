/* JSON-кодек по compile-time metadata (derive json). */
#ifndef CVNRT_JSON_H
#define CVNRT_JSON_H

#include "cvnrt.h"

#ifdef __cplusplus
extern "C" {
#endif

enum {
  CVN_JSON_INT = 1,
  CVN_JSON_BOOL = 2,
  CVN_JSON_STRING = 3,
  CVN_JSON_OPTION = 4,
  CVN_JSON_SEQ = 5,
  CVN_JSON_OBJECT = 6
};

typedef struct cvn_json_type cvn_json_type;

typedef struct {
  const char *name;
  size_t offset;
  const cvn_json_type *type;
} cvn_json_field;

struct cvn_json_type {
  int kind;
  const cvn_json_type *elem;
  const cvn_json_field *fields;
  size_t field_count;
  size_t size;
  size_t align;
  size_t value_offset;
};

extern const cvn_json_type cvn_json_int;
extern const cvn_json_type cvn_json_bool;
extern const cvn_json_type cvn_json_string;

cvn_result_string cvn_json_encode(const cvn_json_type *t,
                                  const void *value, cvn_allocator a);
cvn_error cvn_json_decode(const cvn_json_type *t, const char *data,
                          int64_t len, cvn_allocator a, void *out);
void cvn_json_free(const cvn_json_type *t, void *value);

#ifdef __cplusplus
}
#endif

#endif
