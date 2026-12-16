/* Домены-пулы (этап 7): маршрутизация задач по пулам, свой serial lane у
   каждого домена, кросс-пуловые await и каналы, изоляция лейнов.

   Запуск: test_pool [workers]. Таблица пулов фиксированная:
   main — остаток воркеров, db — 3 воркера (лейн + два параллельных, иначе
   двум lock-free задачам одного домена негде пересечься). Главное наблюдение
   фиксируется указателями в env: сама запись env копируется в задачу, поэтому
   скалярные поля структуры до вызывающего не доходят. */
#include "cvnrt.h"

#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int failures = 0;

#define CHECK(cond, msg)                                                     \
  do {                                                                       \
    if (!(cond)) {                                                           \
      fprintf(stderr, "FAIL: %s\n", msg);                                    \
      failures++;                                                            \
    }                                                                        \
  } while (0)

static const cvn_pool_spec g_specs[] = {{"main", 0}, {"db", 3}};
#define POOL_MAIN 0
#define POOL_DB 1
#define DB_WORKERS 3

static cvn_string lit(const char *s) {
  cvn_string r;
  r.ptr = (char *)s;
  r.len = (int64_t)strlen(s);
  r.cap = r.len + 1;
  memset(&r.alloc, 0, sizeof r.alloc);
  return r;
}

/* --- 1. impure-задача домена: исполняется на воркере своего пула ---------- */

typedef struct {
  int *pool_seen;
  int *worker_seen;
  int *ran;
} imp_env;

static void impure_task(void *p) {
  imp_env *e = (imp_env *)p;
  int r = 0;
  *e->worker_seen = cvn_worker_id();
  *e->pool_seen = cvn_pool_id();
  *e->ran = 1;
  cvn_task_finish_current(&r, (int64_t)sizeof r);
}

/* --- 2. две lock-free задачи домена db обязаны пересечься ---------------- */

typedef struct {
  _Atomic int *started;
  int *both;
  int *worker;
  int *pool;
} lf_env;

static void lf_task(void *p) {
  lf_env *e = (lf_env *)p;
  int spin = 0;
  int r;
  (void)atomic_fetch_add(e->started, 1);
  *e->worker = cvn_worker_id();
  *e->pool = cvn_pool_id();
  /* Ждём второго участника: в домене db два не-лейновых воркера, значит обе
     задачи пойдут параллельно. Предел — чтобы отсутствие второго было
     провалом, а не вечным циклом. */
  while (atomic_load(e->started) < 2 && spin < 20000000)
    spin++;
  r = (atomic_load(e->started) >= 2 && *e->pool == POOL_DB) ? 1 : 0;
  *e->both = r;
  cvn_task_finish_current(&r, (int64_t)sizeof r);
}

/* --- 3. изоляция лейнов: db-задача ждёт флаг, main-задача его ставит ----- */

typedef struct {
  _Atomic int *flag;
  long limit;
  int *ok;
} wait_env;

static void wait_flag_task(void *p) {
  wait_env *e = (wait_env *)p;
  long i = 0;
  while (i < e->limit) {
    if (atomic_load(e->flag) != 0) {
      *e->ok = 1;
      break;
    }
    i++;
  }
  cvn_task_finish_current(e->ok, (int64_t)sizeof(int));
}

static void set_flag_task(void *p) {
  /* Env копируется в запись задачи, поэтому флаг передаётся указателем:
     иначе задача выставила бы флаг в собственной копии env. */
  _Atomic int **slot = (_Atomic int **)p;
  int r = 1;
  atomic_store(*slot, 1);
  cvn_task_finish_current(&r, (int64_t)sizeof r);
}

/* --- 4. кросс-пуловой await в обратную сторону: db ждёт main ------------- */

typedef struct {
  int *ok;
} nest_env;

static void main_leaf_task(void *p) {
  int v = *(int *)p + 1;
  cvn_task_finish_current(&v, (int64_t)sizeof v);
}

static void db_outer_task(void *p) {
  nest_env *e = (nest_env *)p;
  int seed = 41;
  int ok = 0;
  cvn_task *t = cvn_task_spawn_typed(main_leaf_task, &seed,
                                     (int64_t)sizeof seed,
                                     (int64_t)sizeof(int), 0,
                                     CVN_RESULT_OPAQUE_KIND, 0, 0, POOL_MAIN);
  if (t != NULL) {
    int *res = (int *)cvn_task_await(t);
    if (res != NULL && *res == 42 && cvn_pool_id() == POOL_DB)
      ok = 1;
    cvn_task_release(t);
  }
  *e->ok = ok;
  cvn_task_finish_current(e->ok, (int64_t)sizeof(int));
}

/* --- 5. канал между доменами -------------------------------------------- */

typedef struct {
  void *ch;
  int *ok;
} send_env;

static void db_sender_task(void *p) {
  send_env *e = (send_env *)p;
  int ok = 0;
  if (cvn_pool_id() == POOL_DB &&
      cvn_channel_send(e->ch, lit("from-db")).code == 0)
    ok = 1;
  *e->ok = ok;
  cvn_task_finish_current(e->ok, (int64_t)sizeof(int));
}

/* --- 6. Граница аллокаторов: arena создана в одном домене ----------------
   arena/stack/fixed не потокобезопасны, поэтому debug-сборка отказывается
   работать с ними из чужого домена. Проверка фатальна (процесс завершается
   кодом 3), поэтому она запускается отдельным режимом `arena-cross`, а
   ожидание кода возврата остаётся за тестовым раннером. */

typedef struct {
  cvn_allocator arena;
} cross_env;

static void cross_pool_alloc_task(void *p) {
  cross_env *e = (cross_env *)p;
  int r = 0;
  (void)cvn_alloc_bytes(e->arena, 16);
  cvn_task_finish_current(&r, (int64_t)sizeof r);
}

static cvn_error run_arena_cross(void) {
  cross_env e;
  cvn_task *t;
  cvn_error err;
  memset(&err, 0, sizeof err);
  e.arena = cvn_arena_allocator(cvn_c_allocator(), 256);
  CHECK(cvn_pool_id() == POOL_MAIN, "arena создана в домене main");
  t = cvn_task_spawn_typed(cross_pool_alloc_task, &e, (int64_t)sizeof e,
                           (int64_t)sizeof(int), 0,
                           CVN_RESULT_OPAQUE_KIND, 0, 0, POOL_DB);
  if (t != NULL) {
    (void)cvn_task_await(t);
    cvn_task_release(t);
  }
  return err;
}

static int g_workers = 6;

static cvn_error run_tests(void) {
  cvn_error err;
  int main_size;
  int db_size;
  memset(&err, 0, sizeof err);

  main_size = cvn_pool_size(POOL_MAIN);
  db_size = cvn_pool_size(POOL_DB);

  /* Таблица пулов и их размеры. main получает остаток, но не меньше одного. */
  CHECK(cvn_pool_count() == 2, "два домена объявлены");
  CHECK(db_size == DB_WORKERS, "db получил своих воркеров");
  CHECK(main_size >= 1, "main получил хотя бы одного воркера");
  CHECK(main_size + db_size >= g_workers, "общий пул не меньше запрошенного");
  CHECK(cvn_pool_name(POOL_MAIN) != NULL &&
            strcmp(cvn_pool_name(POOL_MAIN), "main") == 0,
        "имя main");
  CHECK(cvn_pool_name(POOL_DB) != NULL &&
            strcmp(cvn_pool_name(POOL_DB), "db") == 0,
        "имя db");
  CHECK(cvn_pool_at(POOL_DB, 0) == POOL_DB, "pool_at: hard index");
  CHECK(cvn_pool_pick(POOL_MAIN, 2) >= POOL_MAIN &&
            cvn_pool_pick(POOL_MAIN, 2) < 2,
        "pool_pick: family range");
  CHECK(cvn_pool_size(99) == -1, "нет пула 99");
  CHECK(cvn_pool_name(99) == NULL, "нет имени пула 99");
  CHECK(cvn_pool_id() == POOL_MAIN, "корень в домене main");

  /* 1. impure-задача домена db. */
  {
    imp_env e;
    cvn_task *t;
    int ran = 0;
    int pool_seen = -1;
    int worker_seen = -1;
    int dynamic_pool = POOL_DB;
    memset(&e, 0, sizeof e);
    e.ran = &ran;
    e.pool_seen = &pool_seen;
    e.worker_seen = &worker_seen;
    t = cvn_task_spawn_typed(impure_task, &e, (int64_t)sizeof e,
                             (int64_t)sizeof(int), 0,
                             CVN_RESULT_OPAQUE_KIND, 0, 0, dynamic_pool);
    CHECK(t != NULL, "spawn impure в db");
    if (t != NULL) {
      (void)cvn_task_await(t);
      cvn_task_release(t);
    }
    CHECK(ran == 1, "impure-задача домена db исполнилась");
    CHECK(pool_seen == POOL_DB, "impure-задача осталась в своём домене");
    CHECK(worker_seen >= main_size && worker_seen < main_size + db_size,
          "impure-задача db на воркере своего пула");
  }

  /* 2. Две lock-free задачи домена db пересекаются. */
  {
    _Atomic int started;
    int both[2] = {0, 0};
    int workers[2] = {-1, -1};
    int pools[2] = {-1, -1};
    lf_env lf[2];
    cvn_task *lt[2];
    int i;
    atomic_init(&started, 0);
    memset(lf, 0, sizeof lf);
    for (i = 0; i < 2; i++) {
      lf[i].started = &started;
      lf[i].both = &both[i];
      lf[i].worker = &workers[i];
      lf[i].pool = &pools[i];
      lt[i] = cvn_task_spawn_typed(lf_task, &lf[i], (int64_t)sizeof lf[i],
                                   (int64_t)sizeof(int), 1,
                                   CVN_RESULT_OPAQUE_KIND, 0, 0, POOL_DB);
      CHECK(lt[i] != NULL, "spawn lock-free в db");
    }
    for (i = 0; i < 2; i++) {
      if (lt[i] != NULL) {
        (void)cvn_task_await(lt[i]);
        cvn_task_release(lt[i]);
      }
    }
    CHECK(both[0] == 1 && both[1] == 1,
          "две lock-free задачи домена db перекрылись");
    CHECK(workers[0] != workers[1], "они исполнялись на разных воркерах");
    CHECK(pools[0] == POOL_DB && pools[1] == POOL_DB, "оба сайта в db");
  }

  /* 3. Изоляция лейнов: две impure-задачи разных доменов не блокируют
     друг друга. При отказе изоляции wait_flag_task крутится до предела и
     проваливает проверку (детерминированно, без таймаута). */
  {
    _Atomic int flag;
    _Atomic int *flag_ref;
    wait_env we;
    cvn_task *waiter;
    cvn_task *setter;
    int wait_ok = 0;
    atomic_init(&flag, 0);
    flag_ref = &flag;
    memset(&we, 0, sizeof we);
    we.flag = &flag;
    we.limit = 50000000L;
    we.ok = &wait_ok;
    waiter = cvn_task_spawn_typed(wait_flag_task, &we, (int64_t)sizeof we,
                                  (int64_t)sizeof(int), 0,
                                  CVN_RESULT_OPAQUE_KIND, 0, 0, POOL_DB);
    setter = cvn_task_spawn_typed(set_flag_task, &flag_ref,
                                  (int64_t)sizeof flag_ref,
                                  (int64_t)sizeof(int), 0,
                                  CVN_RESULT_OPAQUE_KIND, 0, 0, POOL_MAIN);
    CHECK(waiter != NULL && setter != NULL, "spawn барьера изоляции");
    if (waiter != NULL) {
      (void)cvn_task_await(waiter);
      cvn_task_release(waiter);
    }
    if (setter != NULL) {
      (void)cvn_task_await(setter);
      cvn_task_release(setter);
    }
    CHECK(wait_ok == 1, "db-задача увидела флаг от main-задачи");
  }

  /* 4. Обратный кросс-пуловой await: db-задача ждёт задачу домена main. */
  {
    nest_env ne;
    cvn_task *t;
    int ok = 0;
    memset(&ne, 0, sizeof ne);
    ne.ok = &ok;
    t = cvn_task_spawn_typed(db_outer_task, &ne, (int64_t)sizeof ne,
                             (int64_t)sizeof(int), 0,
                             CVN_RESULT_OPAQUE_KIND, 0, 0, POOL_DB);
    CHECK(t != NULL, "spawn db_outer");
    if (t != NULL) {
      (void)cvn_task_await(t);
      cvn_task_release(t);
    }
    CHECK(ok == 1, "await из домена db в домен main");
  }

  /* 5. Канал между доменами: отправка из db, приём в main. */
  {
    cvn_result_ptr cr = cvn_channel_new(cvn_c_allocator(), 1);
    send_env se;
    cvn_task *t;
    int send_ok = 0;
    CHECK(cr.tag == 0u, "канал создан");
    if (cr.tag == 0u) {
      memset(&se, 0, sizeof se);
      se.ch = cr.u.ok;
      se.ok = &send_ok;
      t = cvn_task_spawn_typed(db_sender_task, &se, (int64_t)sizeof se,
                               (int64_t)sizeof(int), 0,
                               CVN_RESULT_OPAQUE_KIND, 0, 0, POOL_DB);
      CHECK(t != NULL, "spawn отправителя из db");
      {
        cvn_result_string r = cvn_channel_recv(cr.u.ok);
        CHECK(r.tag == 0u, "приём в домене main");
        if (r.tag == 0u) {
          CHECK(r.u.ok.len == 7 && r.u.ok.ptr != NULL &&
                    memcmp(r.u.ok.ptr, "from-db", 7) == 0,
                "строка пришла из домена db");
          cvn_str_destroy(&r.u.ok);
        }
      }
      if (t != NULL) {
        (void)cvn_task_await(t);
        cvn_task_release(t);
      }
      CHECK(send_ok == 1, "отправка из db прошла");
      cvn_channel_free(cr.u.ok);
    }
  }

  return err;
}

int main(int argc, char **argv) {
  cvn_error e;
  if (argc > 1 && strcmp(argv[1], "arena-cross") == 0) {
    /* Ожидается фатальный отказ guard'а аллокатора (exit 3). */
    (void)cvn_exec_run_pools(CVN_THREADS_FIBER, run_arena_cross, 3, 64,
                             g_specs, 2);
    fprintf(stderr, "FAIL: guard аллокатора не сработал\n");
    return 5;
  }
  if (argc > 1)
    g_workers = atoi(argv[1]);
  if (g_workers < DB_WORKERS + 1)
    g_workers = DB_WORKERS + 1;
  e = cvn_exec_run_pools(CVN_THREADS_FIBER, run_tests, g_workers, 64,
                         g_specs, 2);
  if (e.code != 0) {
    fprintf(stderr, "exec error: %d\n", (int)e.code);
    return 2;
  }
  /* После исполнителя домена нет, а все записи задач освобождены. */
  CHECK(cvn_pool_id() == -1, "вне исполнителя домена нет");
  CHECK(cvn_pool_count() == 0, "пулы освобождены");
  CHECK(cvn_task_live_count() == 0, "записи задач освобождены");
  if (failures != 0)
    return 1;
  printf("c-pool-ok\n");
  return 0;
}
